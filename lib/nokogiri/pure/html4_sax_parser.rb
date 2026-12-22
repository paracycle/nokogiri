# frozen_string_literal: true

module Nokogiri
  module Pure
    # Streaming & incremental HTML4 SAX parser (libxml2-compatible).
    # Reuses Html4Parser's frozen lookup tables, tag IDs, auto-close rules, and entity decoder.
    class Html4SaxParser
      CHAR_CLASS             = Html4Parser::CHAR_CLASS
      LOWER_BYTE             = Html4Parser::LOWER_BYTE
      MASK_WS                = Html4Parser::MASK_WS
      MASK_TAG_START         = Html4Parser::MASK_TAG_START
      MASK_TAG_CHAR          = Html4Parser::MASK_TAG_CHAR
      MASK_ATTR_STOP         = Html4Parser::MASK_ATTR_STOP
      MASK_UNQUOTED_STOP     = Html4Parser::MASK_UNQUOTED_STOP
      TAG_FLAGS              = Html4Parser::TAG_FLAGS
      PACKED_TAG_NAME        = Html4Parser::PACKED_TAG_NAME
      PACKED_TAG_ID          = Html4Parser::PACKED_TAG_ID
      PACKED_TAG_NAME2       = Html4Parser::PACKED_TAG_NAME2
      PACKED_TAG_ID2         = Html4Parser::PACKED_TAG_ID2
      PACKED_ATTR_NAME       = Html4Parser::PACKED_ATTR_NAME
      PACKED_ATTR_NAME2      = Html4Parser::PACKED_ATTR_NAME2
      FLAG_VOID              = Html4Parser::FLAG_VOID
      FLAG_RAW_TEXT          = Html4Parser::FLAG_RAW_TEXT
      FLAG_RCDATA            = Html4Parser::FLAG_RCDATA
      FLAG_HEAD_ELEM         = Html4Parser::FLAG_HEAD_ELEM
      FLAG_CLOSES_P          = Html4Parser::FLAG_CLOSES_P
      FLAG_AUTOCLOSE_SPECIAL = Html4Parser::FLAG_AUTOCLOSE_SPECIAL
      FLAG_OPEN_CLOSABLE     = Html4Parser::FLAG_OPEN_CLOSABLE
      FLAG_BLOCK_BOUNDARY    = Html4Parser::FLAG_BLOCK_BOUNDARY
      TAG_UNKNOWN            = Html4Parser::TAG_UNKNOWN
      TAG_HTML               = Html4Parser::TAG_HTML
      TAG_HEAD               = Html4Parser::TAG_HEAD
      TAG_BODY               = Html4Parser::TAG_BODY
      TAG_FRAMESET           = Html4Parser::TAG_FRAMESET
      TAG_P                  = Html4Parser::TAG_P
      TAG_LI                 = Html4Parser::TAG_LI
      TAG_DT                 = Html4Parser::TAG_DT
      TAG_DD                 = Html4Parser::TAG_DD
      TAG_UL                 = Html4Parser::TAG_UL
      TAG_OL                 = Html4Parser::TAG_OL
      TAG_DL                 = Html4Parser::TAG_DL
      TAG_DIR                = Html4Parser::TAG_DIR
      TAG_MENU               = Html4Parser::TAG_MENU
      TAG_OPTION             = Html4Parser::TAG_OPTION
      TAG_OPTGROUP           = Html4Parser::TAG_OPTGROUP
      TAG_TABLE              = Html4Parser::TAG_TABLE
      TAG_THEAD              = Html4Parser::TAG_THEAD
      TAG_TBODY              = Html4Parser::TAG_TBODY
      TAG_TFOOT              = Html4Parser::TAG_TFOOT
      TAG_TR                 = Html4Parser::TAG_TR
      TAG_TD                 = Html4Parser::TAG_TD
      TAG_TH                 = Html4Parser::TAG_TH
      TAG_COLGROUP           = Html4Parser::TAG_COLGROUP
      TAG_CAPTION            = Html4Parser::TAG_CAPTION
      TAG_A                  = Html4Parser::TAG_A
      TAG_NOSCRIPT           = Html4Parser::TAG_NOSCRIPT
      TAG_OBJECT             = Html4Parser::TAG_OBJECT

      def initialize(handler, encoding = nil, replace_entities: true, push_mode: false)
        @handler          = handler
        @encoding         = encoding # Ruby Encoding or nil (autodetect)
        @replace_entities = replace_entities
        @push_mode        = push_mode
        @options          = 0
        @started          = false
        @finished         = false

        @name_stack       = []
        @tag_id_stack     = []
        @depth            = 0
        @top_tag_id       = TAG_UNKNOWN
        @in_body          = false
        @seen_head        = false
        @seen_body        = false
        @at_doc_start     = true

        # Incremental buffer for PushParser & streaming parse_io/parse_file
        @buffer           = +""
        @raw_buf          = String.new(encoding: Encoding::ASCII_8BIT)
        @stream_enc       = encoding
        @enc_resolved     = false
        @bom_enc          = nil
        @meta_enc_applied = false
        @enc_conv         = nil
        @raw_mode_tag     = nil # Tag name if paused inside <script>/<style>/<title>/<textarea>
        @raw_mode_rcdata  = false
        @line             = 1
        @column           = 1
      end

      attr_reader :line, :column
      attr_accessor :options

      def parse_complete(raw_input)
        return if raw_input.nil?

        str = prepare_full_input(raw_input)
        start_doc_once
        if str && !str.empty?
          @buffer = str
          consume_buffer(true)
        end
        finish_document
      end

      # Incremental streaming IO parser (O(1) buffer memory, emits callbacks before EOF)
      def parse_io(io)
        mode, reusable = classify_stream_io(io)
        if mode == :readpartial
          if reusable
            buf = String.new(capacity: 16384, encoding: Encoding::ASCII_8BIT)
            while !@finished
              begin
                chunk = io.readpartial(16384, buf)
              rescue EOFError
                break
              end
              break if chunk.nil?
              next if chunk.empty?
              feed_chunk(chunk, false)
            end
          else
            while !@finished
              begin
                chunk = io.readpartial(16384)
              rescue EOFError
                break
              end
              break if chunk.nil?
              next if chunk.empty?
              feed_chunk(chunk, false)
            end
          end
        else
          arity = io.method(:read).arity
          if arity == 0
            data = io.read
            feed_chunk(data, false) if data && !data.empty?
          else
            while !@finished
              chunk = io.read(16384)
              break if chunk.nil? || chunk.empty?
              feed_chunk(chunk, false)
            end
          end
        end

        feed_chunk("", true) unless @finished
        nil
      end

      def feed_chunk(chunk, last_chunk = false)
        start_doc_once

        if chunk && !chunk.empty?
          if @encoding.nil? && !@enc_resolved && chunk.encoding != Encoding::ASCII_8BIT &&
              chunk.encoding != Encoding::UTF_8 && chunk.encoding != Encoding::US_ASCII
            @stream_enc = chunk.encoding
            @enc_resolved = true
          end
          @raw_buf << (chunk.encoding == Encoding::ASCII_8BIT ? chunk : chunk.b)
        end

        unless @enc_resolved
          if @raw_buf.bytesize == 0
            if last_chunk
              @enc_resolved = true
              @stream_enc ||= Encoding::UTF_8
              consume_buffer(true)
              finish_document
            end
            return
          end

          unless last_chunk
            rlen = @raw_buf.bytesize
            b0 = @raw_buf.getbyte(0)
            if b0 == 0xEF || b0 == 0xFF || b0 == 0xFE || b0 == 0x00
              return if rlen < 4
            elsif b0 == 60 # '<'
              return if rlen < 2
              b1 = @raw_buf.getbyte(1)
              if b1 == 0x00
                return if rlen < 4
              elsif b1 == 63 && @encoding.nil? # '<?xml ... encoding="..." ?>'
                return unless @raw_buf.byteindex(">")
              end
            end
          end

          resolve_stream_encoding
          @enc_resolved = true
        end

        decode_and_consume(last_chunk)
        finish_document if last_chunk
      end

      private

      def start_doc_once
        return if @started
        @started = true
        @handler.start_document
      end

      def finish_document
        return if @finished
        @finished = true

        # Close any remaining open raw-text element
        if @raw_mode_tag
          unless @buffer.empty?
            raw_tail = @buffer.byteindex("\0") ? @buffer.gsub("\0", "\uFFFD") : @buffer
            raw_tail = normalize_cr(raw_tail) if raw_tail.byteindex("\r")
            if @raw_mode_rcdata
              text = Html4Parser.decode_html_entities(raw_tail)
              @handler.characters(text) unless text.empty?
            else
              @handler.cdata_block(raw_tail)
            end
            @buffer = +""
          end
          @handler.end_element(@raw_mode_tag)
          @raw_mode_tag = nil
        end

        # Close any remaining open elements in reverse order
        while @depth > 0
          pop_one
        end

        @handler.end_document
      end

      def classify_stream_io(io)
        return [:read, false] unless io.respond_to?(:readpartial)

        rm = io.method(:read)
        rpm = io.method(:readpartial)
        return [:read, false] if rpm.arity == 0

        if rm.owner == rpm.owner
          return [:readpartial, rpm.owner == IO]
        end

        if defined?(StringIO) && rm.owner == StringIO && rpm.owner == StringIO.instance_method(:readpartial).owner
          return [:readpartial, true]
        end

        [:read, false]
      rescue NameError
        [:read, false]
      end

      # The HTML half of libxml2's xmlDetectEncoding: UTF-8/UTF-16 BOMs, or a BOM-less UTF-16 "<?".
      # HTML never sniffs UTF-32, and never guesses UTF-16 from a plain "<".
      # Returns [encoding or nil, BOM bytes to skip].
      def detect_bom(raw)
        return [nil, 0] if raw.bytesize < 4

        b0 = raw.getbyte(0)
        b1 = raw.getbyte(1)
        b2 = raw.getbyte(2)
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          [Encoding::UTF_8, 3]
        elsif b0 == 0xFF && b1 == 0xFE
          [Encoding::UTF_16LE, 2]
        elsif b0 == 0xFE && b1 == 0xFF
          [Encoding::UTF_16BE, 2]
        elsif @encoding.nil? && b0 == 0x3C && b1 == 0 && b2 == 0x3F && raw.getbyte(3) == 0
          [Encoding::UTF_16LE, 0]
        elsif @encoding.nil? && b0 == 0 && b1 == 0x3C && b2 == 0 && raw.getbyte(3) == 0x3F
          [Encoding::UTF_16BE, 0]
        else
          [nil, 0]
        end
      end

      def prepare_full_input(raw_input)
        return "" if raw_input.empty?

        bom_enc, bom_skip = detect_bom(raw_input)
        work = raw_input
        if bom_skip > 0 && (@encoding.nil? || bom_enc == @encoding || (@encoding == Encoding::US_ASCII && bom_enc == Encoding::UTF_8))
          work = raw_input.byteslice(bom_skip, raw_input.bytesize - bom_skip)
        else
          bom_enc = nil if bom_skip > 0
        end

        # Determine encoding: explicit override wins; otherwise BOM, then <meta charset> / XML decl
        source_enc = @encoding || bom_enc
        unless source_enc
          detected = detect_meta_encoding_fast(work)
          source_enc = resolve_declared_encoding(detected) if detected
        end

        if source_enc.nil?
          if work.encoding != Encoding::ASCII_8BIT && work.encoding != Encoding::UTF_8 && work.encoding != Encoding::US_ASCII
            source_enc = work.encoding
          else
            source_enc = Encoding::UTF_8
          end
        end

        transcode_with_errors(work, source_enc)
      end

      def resolve_stream_encoding
        raw = @raw_buf
        bom_enc, bom_skip = detect_bom(raw)
        if bom_skip > 0
          if @encoding.nil? || bom_enc == @encoding || (@encoding == Encoding::US_ASCII && bom_enc == Encoding::UTF_8)
            @raw_buf = raw.byteslice(bom_skip, raw.bytesize - bom_skip)
            raw = @raw_buf
            @bom_enc = bom_enc
          end
        elsif bom_enc
          @bom_enc = bom_enc
        end

        if @encoding
          @stream_enc = @encoding
        elsif @bom_enc
          @stream_enc = @bom_enc
        else
          detected = detect_meta_encoding_fast(raw)
          if detected && (resolved = resolve_declared_encoding(detected))
            @stream_enc = resolved
            @meta_enc_applied = true
          else
            @stream_enc = Encoding::UTF_8
          end
        end
      end

      def append_to_buffer(decoded)
        if @buffer.empty?
          @buffer = decoded.frozen? ? decoded.dup : decoded
        else
          @buffer = @buffer.frozen? ? (@buffer + decoded) : (@buffer << decoded)
        end
      end

      def first_non_ascii_index(raw)
        return nil if raw.ascii_only?

        i = 0
        rlen = raw.bytesize
        while i < rlen
          return i if raw.getbyte(i) >= 128
          i += 1
        end
        nil
      end

      def decode_and_consume(last_chunk)
        loop do
          if @raw_buf.empty?
            if last_chunk && @enc_conv
              decoded = decode_raw_buf_step(true)
              append_to_buffer(decoded) if decoded && !decoded.empty?
            end
            consume_buffer(last_chunk)
            return
          end

          # While still before <body> in autodetect mode, parse any ASCII prefix before the first
          # non-ASCII byte so a chunk-split <meta charset="..."> switches @stream_enc in time.
          if @encoding.nil? && @bom_enc.nil? && !@meta_enc_applied && !@in_body &&
              (@stream_enc.nil? || @stream_enc == Encoding::UTF_8 || @stream_enc == Encoding::US_ASCII)
            non_ascii = first_non_ascii_index(@raw_buf)
            if non_ascii && non_ascii > 0
              prefix = @raw_buf.byteslice(0, non_ascii).force_encoding(Encoding::UTF_8)
              @raw_buf = @raw_buf.byteslice(non_ascii, @raw_buf.bytesize - non_ascii)
              append_to_buffer(prefix)
              consume_buffer(false)
              next
            end
          end

          decoded = decode_raw_buf_step(last_chunk)
          append_to_buffer(decoded) if decoded && !decoded.empty?
          consume_buffer(last_chunk)
          return
        end
      end

      def decode_raw_buf_step(last_chunk)
        enc = @stream_enc || Encoding::UTF_8
        if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
          rlen = @raw_buf.bytesize
          return "" if rlen == 0

          take = rlen
          unless last_chunk
            tail = incomplete_utf8_tail_bytes(@raw_buf, rlen)
            take = rlen - tail
            return "" if take == 0
          end
          slice = take == rlen ? @raw_buf : @raw_buf.byteslice(0, take)
          @raw_buf = take == rlen ? String.new(encoding: Encoding::ASCII_8BIT) : @raw_buf.byteslice(take, rlen - take)
          s = slice.force_encoding(Encoding::UTF_8)
          unless s.valid_encoding?
            msg = "Invalid bytes in character encoding"
            @handler.error(msg)
            if @push_mode && @encoding && (@options & XML::ParseOptions::RECOVER) == 0
              raise XML::SyntaxError.new(msg, line: @line, column: @column, level: 2)
            end
            s = s.scrub
          end
          s
        else
          ec = (@enc_conv ||= Encoding::Converter.new(enc, Encoding::UTF_8))
          s = String.new("", encoding: Encoding::UTF_8)
          loop do
            res = ec.primitive_convert(@raw_buf, s, nil, nil, partial_input: !last_chunk)
            if res == :finished || res == :source_buffer_empty
              break
            elsif res == :destination_buffer_full
              next
            else
              msg = "Invalid bytes in character encoding"
              @handler.error(msg)
              if @push_mode && @encoding && (@options & XML::ParseOptions::RECOVER) == 0
                raise XML::SyntaxError.new(msg, line: @line, column: @column, level: 2)
              end
              s << "\uFFFD"
            end
          end
          s
        end
      end

      def maybe_apply_meta_encoding(attrs)
        charset = nil
        has_content_type = false
        content_val = nil
        i = 0
        len = attrs.length
        while i < len
          pair = attrs[i]
          aname = pair[0]
          aval = pair[1]
          if aval
            if aname == "charset"
              cs = aval.strip
              unless cs.empty?
                charset = cs
                break
              end
            elsif aname == "http-equiv"
              has_content_type = true if aval.strip.casecmp?("content-type")
            elsif aname == "content"
              content_val = aval
            end
          end
          i += 1
        end

        if charset.nil? && has_content_type && content_val
          if (m = content_val.match(/\bcharset\s*=\s*["']?([\w\-]+)/i))
            charset = m[1]
          end
        end
        return unless charset && !charset.empty?

        resolved = resolve_declared_encoding(charset)
        if resolved
          @stream_enc = resolved
          @enc_conv = nil
          @meta_enc_applied = true
        end
      end

      def incomplete_utf8_tail_bytes(raw, rlen)
        return 0 if rlen == 0
        last = raw.getbyte(rlen - 1)
        return 0 if last < 0x80

        i = rlen - 1
        min_i = rlen > 4 ? rlen - 4 : 0
        while i >= min_i
          b = raw.getbyte(i)
          if (b & 0xC0) != 0x80
            expected = b < 0xE0 ? 2 : (b < 0xF0 ? 3 : (b < 0xF8 ? 4 : 1))
            have = rlen - i
            return have < expected ? have : 0
          end
          i -= 1
        end
        0
      end

      def transcode_with_errors(raw, source_enc)
        if source_enc == Encoding::UTF_8
          s = (raw.encoding == Encoding::UTF_8) ? raw : raw.dup.force_encoding(Encoding::UTF_8)
          unless s.valid_encoding?
            @handler.error("Invalid bytes in character encoding")
            s = s.scrub
          end
          s
        else
          s = (raw.encoding == source_enc) ? raw : raw.dup.force_encoding(source_enc)
          if s.valid_encoding?
            s.encode(Encoding::UTF_8)
          else
            @handler.error("Invalid bytes in character encoding")
            s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
          end
        end
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
        @handler.error("Invalid bytes in character encoding")
        raw.dup.force_encoding(Encoding::BINARY).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      # libxml2 htmlCharEncCheckAsciiCompatible: a declaration we could read as ASCII cannot name an
      # encoding that garbles ASCII (UTF-16/UTF-32/UTF-7), so such a <meta charset> is ignored.
      # Probed rather than Encoding#ascii_compatible?, which is false for ISO-2022-JP.
      ASCII_PROBE = "<a A=\"/>"
      private_constant :ASCII_PROBE

      def resolve_declared_encoding(label)
        enc = Nokogiri::EncodingHandler.resolve_encoding(label)
        return enc if enc.nil? || enc.ascii_compatible?

        enc if ASCII_PROBE.dup.force_encoding(enc).encode(Encoding::UTF_8) == ASCII_PROBE
      rescue EncodingError
        nil
      end

      # Fast byte-level scan of head section for <meta charset=...> or <meta http-equiv="Content-Type" content="...charset=...">
      def detect_meta_encoding_fast(raw)
        head = raw.bytesize > 4096 ? raw.byteslice(0, 4096) : raw
        bin = head.b
        if (m = bin.match(/\A<\?xml[ \t\r\n][^>]*encoding\s*=\s*["']([^"']+)["']/i))
          return m[1]
        end
        pos = 0
        while (idx = bin.index(/<meta[\s\/]/i, pos))
          gt = bin.index(">", idx)
          break unless gt
          tag = bin.byteslice(idx, gt - idx + 1)
          if (m = tag.match(/\bcharset\s*=\s*["']?([\w\-]+)/i))
            # Check if inside content="...; charset=..." or direct charset="..."
            return m[1]
          end
          pos = gt + 1
        end
        nil
      end

      def consume_buffer(eof)
        str = @buffer
        len = str.bytesize
        pos = 0
        table = CHAR_CLASS

        while pos < len
          # If currently inside a raw text element (<script>/<style>/<title>/<textarea>)
          if @raw_mode_tag
            close_pos, after_pos = find_raw_close(str, pos, len, @raw_mode_tag)
            if close_pos
              if close_pos > pos
                raw = str.byteslice(pos, close_pos - pos)
                raw = raw.gsub("\0", "\uFFFD") if raw.byteindex("\0")
                raw = normalize_cr(raw) if raw.byteindex("\r")
                if @raw_mode_rcdata
                  raw = Html4Parser.decode_html_entities(raw) if raw.byteindex("&")
                  @handler.characters(raw) unless raw.empty?
                else
                  @handler.cdata_block(raw) unless raw.empty?
                end
              end
              @handler.end_element(@raw_mode_tag)
              @raw_mode_tag = nil
              pos = after_pos
              next
            elsif eof
              raw = str.byteslice(pos, len - pos)
              raw = raw.gsub("\0", "\uFFFD") if raw.byteindex("\0")
              raw = normalize_cr(raw) if raw.byteindex("\r")
              if @raw_mode_rcdata
                raw = Html4Parser.decode_html_entities(raw) if raw.byteindex("&")
                @handler.characters(raw) unless raw.empty?
              else
                @handler.cdata_block(raw) unless raw.empty?
              end
              @handler.end_element(@raw_mode_tag)
              @raw_mode_tag = nil
              pos = len
              break
            else
              # Keep tail in buffer in case '</script>' (or '&entity' in RCDATA) straddles chunk boundary
              keep = @raw_mode_tag.bytesize + 4
              safe_end = len - keep
              if safe_end > pos
                pend = str.byterindex("</")
                if pend && pend >= pos && pend < safe_end && pend + 2 + @raw_mode_tag.bytesize <= len
                  if str.byteslice(pend + 2, @raw_mode_tag.bytesize).casecmp?(@raw_mode_tag)
                    safe_end = pend
                  end
                end
              end
              while safe_end > pos && (str.getbyte(safe_end) & 0xC0) == 0x80
                safe_end -= 1
              end
              if @raw_mode_rcdata && safe_end > pos
                bi = safe_end - 1
                min_bi = safe_end - 36
                min_bi = pos if min_bi < pos
                while bi >= min_bi
                  cb = str.getbyte(bi)
                  break if cb == 59 # ';'
                  if cb == 38 # '&'
                    safe_end = bi
                    break
                  end
                  bi -= 1
                end
              end
              if safe_end > pos
                safe_end -= 1 if str.getbyte(safe_end - 1) == 13 # hold trailing '\r' before possible '\n'
              end
              if safe_end > pos
                raw = str.byteslice(pos, safe_end - pos)
                raw = raw.gsub("\0", "\uFFFD") if raw.byteindex("\0")
                raw = normalize_cr(raw) if raw.byteindex("\r")
                if @raw_mode_rcdata
                  raw = Html4Parser.decode_html_entities(raw) if raw.byteindex("&")
                  @handler.characters(raw) unless raw.empty?
                else
                  @handler.cdata_block(raw) unless raw.empty?
                end
                pos = safe_end
              end
              break
            end
          end

          b = str.getbyte(pos)
          if b == 60 # '<'
            if pos + 1 >= len
              if eof
                ensure_body_for_text
                @handler.characters("<")
                pos = len
              end
              break
            end

            b1 = str.getbyte(pos + 1)
            if (table[b1] & MASK_TAG_START) != 0
              new_pos = try_parse_start_tag(str, pos, len, eof)
              break if new_pos.nil?
              pos = new_pos
            elsif b1 == 47 # '</'
              new_pos = try_parse_end_tag(str, pos, len, eof)
              break if new_pos.nil?
              pos = new_pos
            elsif b1 == 33 # '<!'
              new_pos = try_parse_bang(str, pos, len, eof)
              break if new_pos.nil?
              pos = new_pos
            elsif b1 == 63 # '<?'
              gt = str.byteindex(">", pos + 2)
              if gt
                emit_pi(str, pos, gt)
                pos = gt + 1
              elsif eof
                pos = len
              else
                break
              end
            else
              ensure_body_for_text
              @handler.characters("<")
              pos += 1
            end
          else
            lt = str.byteindex("<", pos)
            text_end = lt || len

            # If streaming (not eof) and there's a dangling '&' near the end, hold it back
            if !eof && lt.nil?
              amp_tail = str.byterindex("&")
              if amp_tail && amp_tail >= pos && (len - amp_tail) <= 36 && !str.byteindex(";", amp_tail)
                text_end = amp_tail
                break if text_end == pos
              end
              if text_end > pos && str.getbyte(text_end - 1) == 13 # hold trailing '\r' before possible '\n'
                text_end -= 1
                break if text_end == pos
              end
            end

            raw = str.byteslice(pos, text_end - pos)
            pos = text_end

            if raw.byteindex("\0")
              raw = raw.delete("\0")
              next if raw.empty?
            end
            raw = normalize_cr(raw) if raw.byteindex("\r")

            if @depth == 0
              # Outside any element: skip pure whitespace; non-whitespace opens <html><body>
              unless all_ws?(raw)
                ensure_body_for_text
                raw = Html4Parser.decode_html_entities(raw) if @replace_entities && raw.byteindex("&")
                @handler.characters(raw)
              end
            else
              if !@in_body && (@top_tag_id == TAG_HEAD || @top_tag_id == TAG_HTML)
                ensure_body_for_text unless all_ws?(raw)
              end
              raw = Html4Parser.decode_html_entities(raw) if @replace_entities && raw.byteindex("&")
              @handler.characters(raw)
            end
          end
        end

        @at_doc_start = false if pos > 0
        @buffer = pos < len ? str.byteslice(pos, len - pos) : +""
      end

      def normalize_cr(s)
        out = s.gsub("\r\n", "\n")
        out.tr!("\r", "\n") if out.byteindex("\r")
        out
      end

      def all_ws?(s)
        table = CHAR_CLASS
        i = 0
        len = s.bytesize
        while i < len
          return false if (table[s.getbyte(i)] & MASK_WS) == 0
          i += 1
        end
        true
      end

      def push_element(name, tag_id, attrs)
        @name_stack[@depth]   = name
        @tag_id_stack[@depth] = tag_id
        @depth += 1
        @top_tag_id = tag_id
        @seen_head = true if tag_id == TAG_HEAD
        if tag_id == TAG_BODY || tag_id == TAG_FRAMESET
          @in_body = true
          @seen_body = true
        end
        @handler.start_element(name, attrs)
      end

      def pop_one
        @depth -= 1
        name = @name_stack[@depth]
        if @depth > 0
          @top_tag_id = @tag_id_stack[@depth - 1]
        else
          @top_tag_id = TAG_UNKNOWN
          @in_body = false
        end
        @handler.end_element(name)
      end

      def ensure_body_for_text
        return if @in_body

        if @depth == 0
          push_element("html", TAG_HTML, [])
          push_element("body", TAG_BODY, []) unless @seen_body
        elsif @top_tag_id == TAG_HEAD
          pop_one
          push_element("body", TAG_BODY, []) unless @seen_body
        elsif @top_tag_id == TAG_HTML
          push_element("body", TAG_BODY, []) unless @seen_body
        end
      end

      def ensure_implicit_structure(tag_id, flags)
        if @depth == 0
          if tag_id == TAG_HTML
            return
          elsif tag_id == TAG_HEAD || tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            push_element("html", TAG_HTML, [])
          elsif (flags & FLAG_HEAD_ELEM) != 0
            push_element("html", TAG_HTML, [])
            push_element("head", TAG_HEAD, []) unless @seen_head || @seen_body
          else
            push_element("html", TAG_HTML, [])
            push_element("body", TAG_BODY, []) unless @seen_body
          end
        elsif @top_tag_id == TAG_HTML
          if tag_id == TAG_HEAD || tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            return
          elsif (flags & FLAG_HEAD_ELEM) != 0
            push_element("head", TAG_HEAD, []) unless @seen_head || @seen_body
          else
            push_element("body", TAG_BODY, []) unless @seen_body
          end
        elsif @top_tag_id == TAG_HEAD
          if (flags & FLAG_HEAD_ELEM) != 0 || tag_id == TAG_NOSCRIPT || tag_id == TAG_OBJECT || tag_id == TAG_UNKNOWN
            return
          elsif tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            pop_one
          else
            pop_one
            push_element("body", TAG_BODY, []) unless @seen_body
          end
        end
      end

      def handle_autoclose(tag_id, flags)
        tflags = TAG_FLAGS
        ids = @tag_id_stack

        if tag_id == TAG_HTML
          return false if @depth > 0 && ids[0] == TAG_HTML
          return true
        elsif tag_id == TAG_BODY
          i = @depth - 1
          while i >= 0
            return false if ids[i] == TAG_BODY
            i -= 1
          end
          pop_one if @top_tag_id == TAG_HEAD
          return true
        elsif tag_id == TAG_HEAD
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            return false if tid == TAG_HEAD || tid == TAG_BODY
            i -= 1
          end
          return true
        end

        if (flags & FLAG_CLOSES_P) != 0
          if @top_tag_id == TAG_P
            pop_one
          else
            i = @depth - 1
            while i >= 0
              tid = ids[i]
              if tid == TAG_P
                pop_one while @depth > i
                break
              end
              break if (tflags[tid] & FLAG_BLOCK_BOUNDARY) != 0
              i -= 1
            end
          end
        end

        if tag_id == TAG_LI
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            if tid == TAG_LI
              pop_one while @depth > i
              break
            end
            break if tid == TAG_UL || tid == TAG_OL || tid == TAG_DIR || tid == TAG_MENU || tid == TAG_TABLE || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_DT
          pop_one while @depth > 0 && @top_tag_id == TAG_DD
        elsif tag_id == TAG_DD
          pop_one while @depth > 0 && @top_tag_id == TAG_DT
        elsif tag_id == TAG_OPTION
          pop_one if @top_tag_id == TAG_OPTION
        elsif tag_id == TAG_OPTGROUP
          pop_one if @top_tag_id == TAG_OPTION
          pop_one if @top_tag_id == TAG_OPTGROUP
        elsif tag_id == TAG_TD || tag_id == TAG_TH
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            if tid == TAG_TD || tid == TAG_TH
              pop_one while @depth > i
              break
            end
            break if tid == TAG_TR || tid == TAG_TABLE || tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_TR
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            if tid == TAG_TR || tid == TAG_TD || tid == TAG_TH || tid == TAG_COLGROUP || tid == TAG_CAPTION
              pop_one while @depth > i
              i = @depth - 1
              next
            end
            break if tid == TAG_TABLE || tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_THEAD || tag_id == TAG_TBODY || tag_id == TAG_TFOOT
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            if tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_TR || tid == TAG_TD || tid == TAG_TH || tid == TAG_COLGROUP || tid == TAG_CAPTION
              pop_one while @depth > i
              i = @depth - 1
              next
            end
            break if tid == TAG_TABLE || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_COLGROUP || tag_id == TAG_CAPTION
          pop_one if @top_tag_id == TAG_COLGROUP || @top_tag_id == TAG_CAPTION
        elsif tag_id == TAG_A
          i = @depth - 1
          while i >= 0
            tid = ids[i]
            if tid == TAG_A
              pop_one while @depth > i
              break
            end
            break if tid == TAG_TABLE || tid == TAG_BODY || tid == TAG_TD || tid == TAG_TH
            i -= 1
          end
        end

        true
      end

      def try_parse_start_tag(str, tag_start, len, eof)
        table = CHAR_CLASS
        lower = LOWER_BYTE
        pos = tag_start + 1

        # Scan tag name
        name_start = pos
        key1 = 1
        key2 = 1
        while pos < len
          b = str.getbyte(pos)
          break if (table[b] & MASK_TAG_CHAR) == 0
          lb = lower[b]
          off = pos - name_start
          if off < 7
            key1 = (key1 << 8) | lb
          elsif off < 14
            key2 = (key2 << 8) | lb
          end
          pos += 1
        end

        # If we hit end of buffer during tag name and not eof, wait for more bytes
        return nil if pos >= len && !eof

        nlen = pos - name_start
        tag_id = TAG_UNKNOWN
        if nlen <= 7
          tag_name = PACKED_TAG_NAME[key1]
          if tag_name
            tag_id = PACKED_TAG_ID[key1]
          else
            tag_name = str.byteslice(name_start, nlen).downcase(:ascii)
          end
        elsif nlen <= 14
          sub = PACKED_TAG_NAME2[key1]
          if sub && (tag_name = sub[key2])
            tag_id = PACKED_TAG_ID2[key1][key2]
          else
            tag_name = str.byteslice(name_start, nlen).downcase(:ascii)
          end
        else
          tag_name = str.byteslice(name_start, nlen).downcase(:ascii)
        end
        tag_name = tag_name.gsub("\0", "\uFFFD") if tag_name.byteindex("\0")

        attrs = []
        self_closing = false
        unclosed_eof = false

        while true
          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          if pos >= len
            return nil unless eof
            @handler.error("Couldn't find end of Start Tag #{tag_name}")
            unclosed_eof = true
            break
          end

          b = str.getbyte(pos)
          if b == 62 # '>'
            pos += 1
            break
          elsif b == 47 # '/'
            if pos + 1 >= len
              return nil unless eof
              pos += 1
              break
            elsif str.getbyte(pos + 1) == 62 # '/>'
              pos += 2
              self_closing = true
              break
            else
              pos += 1
              next
            end
          end

          # Scan attribute name
          astart = pos
          akey1 = 1
          akey2 = 1
          while pos < len
            ab = str.getbyte(pos)
            break if (table[ab] & MASK_ATTR_STOP) != 0
            alb = lower[ab]
            aoff = pos - astart
            if aoff < 7
              akey1 = (akey1 << 8) | alb
            elsif aoff < 14
              akey2 = (akey2 << 8) | alb
            end
            pos += 1
          end
          return nil if pos >= len && !eof

          alen = pos - astart
          if alen == 0
            pos += 1
            next
          end

          if alen <= 7
            attr_name = PACKED_ATTR_NAME[akey1] || str.byteslice(astart, alen).downcase(:ascii)
          elsif alen <= 14
            asub = PACKED_ATTR_NAME2[akey1]
            attr_name = (asub && asub[akey2]) || str.byteslice(astart, alen).downcase(:ascii)
          else
            attr_name = str.byteslice(astart, alen).downcase(:ascii)
          end
          attr_name = attr_name.gsub("\0", "\uFFFD") if attr_name.byteindex("\0")

          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          return nil if pos >= len && !eof

          if pos < len && str.getbyte(pos) == 61 # '='
            pos += 1
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
            if pos >= len
              return nil unless eof
              @handler.error("AttValue: \" or ' expected")
              attrs << [attr_name, ""]
              unclosed_eof = true
              break
            end

            q = str.getbyte(pos)
            if q == 34 || q == 39
              vstart = pos + 1
              qend = str.byteindex(q == 34 ? '"' : "'", vstart)
              if qend
                val = str.byteslice(vstart, qend - vstart)
                pos = qend + 1
              elsif eof
                @handler.error("AttValue: #{q == 34 ? '"' : "'"} expected")
                val = str.byteslice(vstart, len - vstart)
                pos = len
              else
                return nil
              end
            elsif q == 62
              val = ""
            else
              vstart = pos
              while pos < len && (table[str.getbyte(pos)] & MASK_UNQUOTED_STOP) == 0
                pos += 1
              end
              return nil if pos >= len && !eof
              val = str.byteslice(vstart, pos - vstart)
            end

            val = val.gsub("\0", "\uFFFD") if val.byteindex("\0")
            val = normalize_cr(val) if val.byteindex("\r")
            val = Html4Parser.decode_html_entities(val, true) if @replace_entities && val.byteindex("&")
            attrs << [attr_name, val]
          else
            # Boolean / valueless attribute in HTML4 SAX passes nil as value (libxml2 compatible)
            attrs << [attr_name, nil]
          end
        end

        if tag_name == "meta" && @encoding.nil? && @bom_enc.nil? && !@meta_enc_applied && !attrs.empty?
          maybe_apply_meta_encoding(attrs)
        end

        flags = TAG_FLAGS[tag_id]
        unless @in_body
          ensure_implicit_structure(tag_id, flags)
        end
        if unclosed_eof && @push_mode
          ensure_implicit_structure(tag_id, flags) unless @in_body
          return pos
        end
        if @depth > 0 && ((flags & FLAG_AUTOCLOSE_SPECIAL) != 0 || (TAG_FLAGS[@top_tag_id] & FLAG_OPEN_CLOSABLE) != 0)
          keep = handle_autoclose(tag_id, flags)
          return pos unless keep
        end

        if (flags & FLAG_VOID) != 0
          @handler.start_element(tag_name, attrs)
          @handler.end_element(tag_name)
          return pos
        end

        if (flags & (FLAG_RAW_TEXT | FLAG_RCDATA)) != 0
          @handler.start_element(tag_name, attrs)
          if self_closing
            @handler.end_element(tag_name)
          else
            @raw_mode_tag    = tag_name
            @raw_mode_rcdata = (flags & FLAG_RCDATA) != 0
          end
          return pos
        end

        if self_closing
          @handler.start_element(tag_name, attrs)
          @handler.end_element(tag_name)
          return pos
        end

        push_element(tag_name, tag_id, attrs)
        pos
      end

      def try_parse_end_tag(str, tag_start, len, eof)
        table = CHAR_CLASS
        pos = tag_start + 2
        if pos >= len
          return nil unless eof
          ensure_body_for_text
          @handler.characters("</")
          return len
        end
        b2 = str.getbyte(pos)
        if b2 == 62 # '</>'
          return pos + 1
        elsif (table[b2] & MASK_TAG_START) == 0
          gt = str.byteindex(">", pos)
          if gt
            cmt = str.byteslice(pos, gt - pos)
            cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
            cmt = normalize_cr(cmt) if cmt.byteindex("\r")
            @handler.comment(cmt)
            return gt + 1
          elsif eof
            cmt = str.byteslice(pos, len - pos)
            cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
            cmt = normalize_cr(cmt) if cmt.byteindex("\r")
            @handler.comment(cmt)
            return len
          else
            return nil
          end
        end
        name_start = pos

        while pos < len && (table[str.getbyte(pos)] & MASK_TAG_CHAR) != 0
          pos += 1
        end
        return nil if pos >= len && !eof
        name_len = pos - name_start

        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        if pos >= len
          return nil unless eof
          @handler.error("expected '>'")
          return pos if @push_mode
        elsif str.getbyte(pos) == 62 # '>'
          pos += 1
        else
          if str.getbyte(pos) != 60
            gt = str.byteindex(">", pos)
            lt = str.byteindex("<", pos)
            if gt && (lt.nil? || gt < lt)
              @handler.error("expected '>'")
              pos = gt + 1
            elsif lt
              @handler.error("expected '>'")
              pos = lt
            elsif eof
              @handler.error("expected '>'")
              pos = len
            else
              return nil
            end
          else
            @handler.error("expected '>'")
          end
        end

        return pos if name_len == 0

        closing_name = str.byteslice(name_start, name_len).downcase(:ascii)
        closing_name = closing_name.gsub("\0", "\uFFFD") if closing_name.byteindex("\0")
        idx = @depth - 1
        while idx >= 0
          if @name_stack[idx] == closing_name
            pop_one while @depth > idx
            return pos
          end
          idx -= 1
        end

        msg = "Unexpected end tag : #{closing_name}"
        @handler.error(msg)
        if @push_mode && (@options & XML::ParseOptions::RECOVER) == 0
          raise XML::SyntaxError.new(msg, line: @line, column: pos, level: 2)
        end
        pos
      end

      def try_parse_bang(str, pos, len, eof)
        if pos + 2 >= len
          return nil unless eof
          @handler.comment("")
          return len
        end

        b2 = str.getbyte(pos + 2)
        if b2 == 45 # '<!-'
          if pos + 3 >= len
            return nil unless eof
            @handler.comment("-")
            return len
          end
          if str.getbyte(pos + 3) == 45 # '<!--'
            close = str.byteindex("-->", pos + 4)
            if close
              cmt = str.byteslice(pos + 4, close - (pos + 4))
              cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
              cmt = normalize_cr(cmt) if cmt.byteindex("\r")
              @handler.comment(cmt)
              return close + 3
            elsif eof
              @handler.error("Comment not terminated")
              cmt = str.byteslice(pos + 4, len - (pos + 4))
              cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
              cmt = normalize_cr(cmt) if cmt.byteindex("\r")
              cmt = cmt.sub(/--?\z/, "")
              @handler.comment(cmt)
              return len
            else
              return nil
            end
          end
        end

        # DOCTYPE (case-insensitive '<!doctype'): skip to '>' without emitting a comment
        if b2 == 100 || b2 == 68 # 'd' or 'D'
          if pos + 9 <= len
            if str.byteslice(pos + 2, 7).casecmp?("doctype")
              gt = str.byteindex(">", pos + 9)
              return gt ? gt + 1 : (eof ? len : nil)
            end
          elsif !eof
            tail = str.byteslice(pos + 2, len - (pos + 2))
            return nil if "doctype".start_with?(tail.downcase)
          end
        end

        # Bogus comment (including <!>, <!foo>, <![CDATA[...): per libxml2 >= 2.14, emit as comment up to '>'
        gt = str.byteindex(">", pos + 2)
        if gt
          cmt = str.byteslice(pos + 2, gt - (pos + 2))
          cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
          cmt = normalize_cr(cmt) if cmt.byteindex("\r")
          @handler.comment(cmt)
          gt + 1
        elsif eof
          cmt = str.byteslice(pos + 2, len - (pos + 2))
          cmt = cmt.gsub("\0", "\uFFFD") if cmt.byteindex("\0")
          cmt = normalize_cr(cmt) if cmt.byteindex("\r")
          @handler.comment(cmt)
          len
        else
          nil
        end
      end

      def emit_pi(str, pos, gt)
        inner_end = (gt > pos + 2 && str.getbyte(gt - 1) == 63) ? gt - 1 : gt
        tstart = pos + 2
        tpos = tstart
        table = CHAR_CLASS
        while tpos < inner_end && (table[str.getbyte(tpos)] & MASK_TAG_CHAR) != 0
          tpos += 1
        end
        return if tpos == tstart

        target = str.byteslice(tstart, tpos - tstart)
        return if @at_doc_start && pos == 0 && target.casecmp?("xml")

        dstart = tpos
        while dstart < inner_end && (table[str.getbyte(dstart)] & MASK_WS) != 0
          dstart += 1
        end
        data = dstart < inner_end ? str.byteslice(dstart, inner_end - dstart) : ""
        @handler.processing_instruction(target, data)
      end

      def find_raw_close(str, start, len, tag_name)
        lower = LOWER_BYTE
        table = CHAR_CLASS
        tlen = tag_name.bytesize
        search = start

        while search < len
          cand = str.byteindex("</", search)
          return nil unless cand

          name_pos = cand + 2
          return nil if name_pos + tlen > len

          match = true
          k = 0
          while k < tlen
            if lower[str.getbyte(name_pos + k)] != tag_name.getbyte(k)
              match = false
              break
            end
            k += 1
          end

          if match
            after = name_pos + tlen
            return nil if after >= len
            ab = str.getbyte(after)
            if ab == 62 # '>'
              return [cand, after + 1]
            elsif (table[ab] & MASK_WS) != 0 || ab == 47
              gt = str.byteindex(">", after)
              return gt ? [cand, gt + 1] : nil
            end
          end

          search = cand + 2
        end
        nil
      end
    end
  end
end
