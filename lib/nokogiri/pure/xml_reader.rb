# frozen_string_literal: true

require "uri"

module Nokogiri
  module Pure
    # ZJIT-optimized, lazy-token-scanning pure-Ruby XML Pull Reader.
    # Included directly into Nokogiri::XML::Reader to eliminate wrapper indirection.
    # Uses SIMD next-special-byte watermarks (@next_amp, @next_cr), inline ZJIT byte loops
    # for short attributes, 8-byte ASCII 7-bit Fixnum name interning, lazy line tracking,
    # and minimal ivar writes per token.
    module XmlReader
      CHAR_CLASS        = XmlParser::CHAR_CLASS
      MASK_WS           = XmlParser::MASK_WS
      MASK_NAME_START   = XmlParser::MASK_NAME_START
      MASK_NAME_CHAR    = XmlParser::MASK_NAME_CHAR
      ATTR_SPECIAL_BYTE = XmlParser::ATTR_SPECIAL_BYTE
      PREDEFINED        = XmlParser::PREDEFINED_ENTITIES
      XML_NS_URI        = XML::Node::XML_NS_URI

      TYPE_NONE                   = XML::Reader::TYPE_NONE
      TYPE_ELEMENT                = XML::Reader::TYPE_ELEMENT
      TYPE_TEXT                   = XML::Reader::TYPE_TEXT
      TYPE_CDATA                  = XML::Reader::TYPE_CDATA
      TYPE_ENTITY_REFERENCE       = XML::Reader::TYPE_ENTITY_REFERENCE
      TYPE_PROCESSING_INSTRUCTION = XML::Reader::TYPE_PROCESSING_INSTRUCTION
      TYPE_COMMENT                = XML::Reader::TYPE_COMMENT
      TYPE_DOCUMENT_TYPE          = XML::Reader::TYPE_DOCUMENT_TYPE
      TYPE_SIGNIFICANT_WHITESPACE = XML::Reader::TYPE_SIGNIFICANT_WHITESPACE
      TYPE_END_ELEMENT            = XML::Reader::TYPE_END_ELEMENT

      STR_HASH_TEXT    = "#text"
      STR_HASH_COMMENT = "#comment"
      STR_HASH_CDATA   = "#cdata-section"

      MAX_DEPTH      = 256
      MAX_DEPTH_HUGE = 2048

      # Shape-stable initialization: every single ivar initialized in fixed order!
      def _init_reader(source, mem_str, is_io, url, encoding, options_int)
        @source            = source
        @errors            = []
        @explicit_encoding = encoding ? encoding.to_s : nil
        @reported_encoding = @explicit_encoding
        @url               = url
        @options           = options_int
        @max_depth         = (options_int & XML::ParseOptions::HUGE) != 0 ? MAX_DEPTH_HUGE : MAX_DEPTH
        @is_io             = is_io ? true : false
        @io                = is_io ? source : nil
        @io_eof            = !is_io
        @io_use_partial    = is_io && source.is_a?(::IO) && source.respond_to?(:readpartial)
        @raw_buf           = is_io ? String.new(encoding: Encoding::ASCII_8BIT) : nil

        # For memory input: CoW snapshot so caller mutating source string cannot affect parsing
        @mem_raw           = (!is_io && mem_str) ? (mem_str.frozen? ? mem_str : mem_str.dup) : nil
        @stream_enc        = nil
        @initialized_input = false

        # Main UTF-8 scanning buffer & cursor
        @str               = ""
        @len               = 0
        @pos               = 0
        @next_amp          = 0
        @next_cr           = 0

        # Reader document metadata
        @xml_version       = nil
        @state             = 1
        @eof_reached       = false
        @has_root          = false
        @has_fatal_error   = false

        # Current token lazy state
        @node_type         = TYPE_NONE
        @cur_depth         = 0
        @self_closing      = false
        @tok_start         = 0
        @tok_end           = 0

        @name_start        = 0
        @name_len          = 0
        @name_colon        = -1
        @name_str          = nil
        @local_str         = nil
        @prefix_str        = nil
        @ns_uri_str        = nil
        @ns_resolved       = false

        # Lazy attribute span + O(1) SIMD attribute watermark cache
        @attr_src_str      = nil
        @attr_start        = 0
        @attr_end          = 0
        @attr_has_any      = false
        @attr_count_cached = -1
        @attr_parsed       = nil
        @attr_hint_key     = nil
        @attr_hint_pos     = 0

        # Lazy text/comment/cdata/PI value span
        @val_start         = 0
        @val_len           = 0
        @val_has_cr        = false
        @val_has_amp       = false
        @val_str           = nil

        # Open element stack (parallel arrays)
        @elem_depth        = 0
        @qname_stack       = []
        @attr_str_stack    = []
        @attr_start_stack  = []
        @attr_end_stack    = []
        # Packed per-depth state: name colon offset in high bits, has-attributes in low bit.
        @attr_any_stack    = []
        @pending_pop_depth = 0
        @scope_top_depth   = 0

        # Scoped namespace stack
        @ns_prefixes       = []
        @ns_uris           = []
        @ns_depths         = []
        @default_ns_uri    = nil

        # Scoped xml:lang stack
        @lang_vals         = []
        @lang_depths       = []
        @cur_lang          = nil

        # Scoped xml:base stack
        @base_vals         = []
        @base_depths       = []
        @cur_base          = nil

        # DTD entities & attlist metadata
        @entities             = nil
        @param_entities       = nil
        @ext_entities         = nil
        @attlist_non_cdata    = nil
        @default_xmlns        = nil
        @ext_entity_depth     = 0
        @has_unloaded_ext_dtd = false

        # Lossless 7-bit Fixnum-packed name interning pools
        @name_pool         = {}
        @name_pool2        = {}
        @qname_split       = {}

        # Subtree expansion validation watermark
        @validated_until   = 0

        # Perform initial IO read at construction time (matching libxml2's xmlReaderForIO)
        # so non-StandardError exceptions from IO#read propagate immediately from Reader.from_io.
        fill_io_raw_once if @is_io
      end

      # --- Public Reader Accessors ---

      def node_type
        @node_type
      end

      def depth
        @cur_depth
      end

      def state
        @state
      end

      def encoding
        @reported_encoding
      end

      def xml_version
        @xml_version
      end

      def default?
        false
      end

      def empty_element?
        @node_type == TYPE_ELEMENT && @self_closing
      end
      alias_method :self_closing?, :empty_element?

      def value?
        t = @node_type
        t == TYPE_TEXT || t == TYPE_SIGNIFICANT_WHITESPACE ||
          t == TYPE_COMMENT || t == TYPE_CDATA || t == TYPE_PROCESSING_INSTRUCTION
      end

      def lang
        @node_type == TYPE_NONE ? nil : @cur_lang
      end

      def base_uri
        @node_type == TYPE_NONE ? nil : @cur_base
      end

      def name
        t = @node_type
        if t == TYPE_ELEMENT || t == TYPE_END_ELEMENT
          return @name_str if @name_str
          @name_str = intern_slice(@str, @name_start, @name_len)
        elsif t == TYPE_TEXT || t == TYPE_SIGNIFICANT_WHITESPACE
          STR_HASH_TEXT
        elsif t == TYPE_NONE
          nil
        elsif t == TYPE_COMMENT
          STR_HASH_COMMENT
        elsif t == TYPE_CDATA
          STR_HASH_CDATA
        elsif t == TYPE_PROCESSING_INSTRUCTION || t == TYPE_DOCUMENT_TYPE || t == TYPE_ENTITY_REFERENCE
          @name_str ||= intern_slice(@str, @name_start, @name_len)
        end
      end

      def local_name
        t = @node_type
        if t == TYPE_ELEMENT || t == TYPE_END_ELEMENT
          resolve_qname_ns unless @ns_resolved
          @local_str
        else
          name
        end
      end

      def prefix
        t = @node_type
        return nil unless t == TYPE_ELEMENT || t == TYPE_END_ELEMENT

        resolve_qname_ns unless @ns_resolved
        @prefix_str
      end

      def namespace_uri
        t = @node_type
        return nil unless t == TYPE_ELEMENT || t == TYPE_END_ELEMENT

        resolve_qname_ns unless @ns_resolved
        @ns_uri_str
      end

      def value
        t = @node_type
        if t == TYPE_TEXT || t == TYPE_SIGNIFICANT_WHITESPACE
          return @val_str if @val_str
          if @val_len == 0
            @val_str = +""
            return @val_str
          end
          if !@val_has_amp && !@val_has_cr
            @val_str = @str.byteslice(@val_start, @val_len)
            return @val_str
          end
          @val_str = decode_text_value_slow
          return @val_str
        elsif t == TYPE_COMMENT || t == TYPE_CDATA || t == TYPE_PROCESSING_INSTRUCTION
          return @val_str if @val_str
          return nil if @val_len < 0
          if @val_len == 0
            @val_str = +""
            return @val_str
          end
          s = @str.byteslice(@val_start, @val_len)
          if @val_has_cr
            s.gsub!("\r\n", "\n")
            s.tr!("\r", "\n") if s.byteindex("\r")
          end
          @val_str = s
        else
          nil
        end
      end

      def attributes?
        t = @node_type
        return false unless t == TYPE_ELEMENT || t == TYPE_END_ELEMENT

        @attr_has_any
      end

      def attribute_count
        return 0 unless @node_type == TYPE_ELEMENT
        return 0 unless @attr_has_any
        return @attr_count_cached if @attr_count_cached >= 0

        parsed = ensure_attrs_parsed
        @attr_count_cached = parsed.length / 4
      end

      # ZJIT hot-path lazy attribute lookup: O(1) SIMD watermark cache skips non-matching elements
      # with ZERO scanning and jumps straight to the target attribute on matches!
      def attribute(attr_name)
        return nil if attr_name.nil?
        t = @node_type
        return nil unless (t == TYPE_ELEMENT || t == TYPE_END_ELEMENT) && @attr_has_any

        target = attr_name.is_a?(String) ? attr_name : attr_name.to_s
        tlen = target.bytesize
        return nil if tlen == 0

        if (parsed = @attr_parsed)
          i = 0
          plen = parsed.length
          while i < plen
            return parsed[i + 1] if parsed[i] == target
            i += 4
          end
          return nil
        end

        src = @attr_src_str
        astart = @attr_start
        aend = @attr_end

        # O(1) SIMD watermark fast path when scanning forward through @str
        if src.equal?(@str) && t == TYPE_ELEMENT
          hpos = @attr_hint_pos
          if target.equal?(@attr_hint_key) || (@attr_hint_key && target == @attr_hint_key)
            if hpos < astart
              hpos = src.byteindex(target, astart) || @len
              @attr_hint_pos = hpos
            end
          else
            @attr_hint_key = target
            hpos = src.byteindex(target, astart) || @len
            @attr_hint_pos = hpos
          end

          # Not present anywhere in this start tag -> O(1) return nil!
          return nil if hpos >= aend

          # Fast direct extraction when surrounded by whitespace before and '=' + quote right after!
          after = hpos + tlen
          if hpos > astart && src.getbyte(hpos - 1) <= 32 &&
              after + 2 < aend && src.getbyte(after) == 61 # '='
            q = src.getbyte(after + 1)
            if q == 34 || q == 39
              vs = after + 2
              p = vs
              has_special = false
              while p < aend
                vb = src.getbyte(p)
                break if vb == q
                if vb <= 38 && (vb == 38 || vb <= 13)
                  has_special = true
                end
                p += 1
              end
              if p < aend
                # Inline even-quote check before hpos (0 method calls!)
                qi = astart
                qq = 0
                while qi < hpos
                  qb = src.getbyte(qi)
                  if qq != 0
                    qq = 0 if qb == qq
                  elsif qb == 34 || qb == 39
                    qq = qb
                  end
                  qi += 1
                end
                if qq == 0
                  return has_special ? normalize_attr_span_slow(src, vs, p) : src.byteslice(vs, p - vs)
                end
              end
            end
          end
        end

        attribute_scan_full(src, astart, aend, target, tlen)
      end

      def attribute_scan_full(src, pos, aend, target, tlen)
        table = CHAR_CLASS
        t0 = target.getbyte(0)
        atbl = ATTR_SPECIAL_BYTE

        while pos < aend
          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= aend

          ns = pos
          while pos < aend && (table[src.getbyte(pos)] & MASK_NAME_CHAR) != 0
            pos += 1
          end
          nlen = pos - ns
          break if nlen == 0

          matched = false
          if nlen == tlen && src.getbyte(ns) == t0
            matched = true
            k = 1
            while k < tlen
              if src.getbyte(ns + k) != target.getbyte(k)
                matched = false
                break
              end
              k += 1
            end
          end

          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break unless pos < aend && src.getbyte(pos) == 61
          pos += 1
          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= aend

          q = src.getbyte(pos)
          if q == 34 || q == 39
            pos += 1
            vs = pos
            if matched
              has_special = false
              while pos < aend
                vb = src.getbyte(pos)
                break if vb == q
                has_special = true if atbl[vb]
                pos += 1
              end
              break if pos >= aend
              return has_special ? normalize_attr_span_slow(src, vs, pos) : src.byteslice(vs, pos - vs)
            else
              while pos < aend && src.getbyte(pos) != q
                pos += 1
              end
              break if pos >= aend
              pos += 1
            end
          else
            break
          end
        end

        nil
      end

      def attribute_at(index)
        return nil if index.nil?
        t = @node_type
        return nil unless (t == TYPE_ELEMENT || t == TYPE_END_ELEMENT) && @attr_has_any

        idx = Integer(index)
        return nil if idx < 0

        parsed = ensure_attrs_parsed
        off = idx * 4
        off < parsed.length ? parsed[off + 1] : nil
      end

      def attribute_hash
        t = @node_type
        return {} unless t == TYPE_ELEMENT || t == TYPE_END_ELEMENT

        validate_current_element_subtree if t == TYPE_ELEMENT && !@self_closing
        return {} unless @attr_has_any

        parsed = ensure_attrs_parsed
        h = {}
        i = 0
        plen = parsed.length
        while i < plen
          h[parsed[i + 3]] = parsed[i + 1] unless parsed[i + 2]
          i += 4
        end
        h
      end

      def namespaces
        t = @node_type
        return {} unless t == TYPE_ELEMENT || t == TYPE_END_ELEMENT

        validate_current_element_subtree if t == TYPE_ELEMENT && !@self_closing
        return {} unless @attr_has_any

        parsed = ensure_attrs_parsed
        h = {}
        i = 0
        plen = parsed.length
        while i < plen
          h[parsed[i]] = parsed[i + 1] if parsed[i + 2]
          i += 4
        end
        h
      end

      def outer_xml
        t = @node_type
        return nil if t == TYPE_NONE

        if t == TYPE_ELEMENT
          return @str.byteslice(@tok_start, @tok_end - @tok_start) if @self_closing
          end_pos = find_and_validate_matching_end_tag
          @str.byteslice(@tok_start, end_pos - @tok_start)
        elsif t == TYPE_END_ELEMENT
          qname = name
          if @attr_has_any && @attr_src_str && @attr_end > @attr_start
            raw_attrs = @attr_src_str.byteslice(@attr_start, @attr_end - @attr_start).strip
            raw_attrs.empty? ? "<#{qname}/>" : "<#{qname} #{raw_attrs}/>"
          else
            "<#{qname}/>"
          end
        elsif t == TYPE_TEXT || t == TYPE_SIGNIFICANT_WHITESPACE
          Serializer.escape_text(value)
        elsif t == TYPE_COMMENT
          "<!--#{value}-->"
        elsif t == TYPE_CDATA
          "<![CDATA[#{value}]]>"
        elsif t == TYPE_PROCESSING_INSTRUCTION
          v = value
          v && !v.empty? ? "<?#{name} #{v}?>" : "<?#{name}?>"
        else
          nil
        end
      end
      alias_method :read_outer_xml, :outer_xml

      def inner_xml
        t = @node_type
        return nil if t == TYPE_NONE

        if t == TYPE_ELEMENT
          return "" if @self_closing
          inner_end = find_and_validate_matching_end_tag(return_inner_end: true)
          @str.byteslice(@tok_end, inner_end - @tok_end)
        else
          ""
        end
      end
      alias_method :read_inner_xml, :inner_xml

      # --- Core Pull Step (ultra-slim ivar writes, O(1) text classification, 0 line counting!) ---
      def read
        return nil if @eof_reached

        # Deferred pop ONLY when a scope was actually pushed at @pending_pop_depth!
        if @pending_pop_depth != 0
          pop_scopes(@pending_pop_depth)
          @pending_pop_depth = 0
        end

        unless @initialized_input
          initialize_input
          @initialized_input = true
        end

        str = @str
        len = @len
        table = CHAR_CLASS

        while true
          if @pos >= len
            if !@io_eof
              compact_io_buffer
              fill_io_buffer(false)
              str = @str
              len = @len
              next if @pos < len
            end

            if @elem_depth > 0
              unclosed = @qname_stack[@elem_depth - 1]
              raise_syntax_error("Premature end of data in tag #{unclosed} line #{current_line}")
            end
            reset_token_none
            @eof_reached = true
            @state = 4
            return nil
          end

          pos = @pos
          b = str.getbyte(pos)

          if b == 60 # '<'
            if !@io_eof && pos + 9 >= len
              compact_io_buffer
              pos = @pos
              while !@io_eof && pos + 9 >= @len
                fill_io_buffer(false)
              end
              str = @str
              len = @len
              pos = @pos
            end

            if pos + 1 >= len
              raise_syntax_error("Couldn't find end of Start Tag")
            end

            b1 = str.getbyte(pos + 1)
            if b1 == 47 # '</'
              if !@io_eof && !str.byteindex(">", pos + 2)
                compact_io_buffer
                fill_until_present(">")
                str = @str
                len = @len
                pos = @pos
              end
              @tok_start = pos
              @pos = pos + 2
              read_end_tag
              return self
            elsif (table[b1] & MASK_NAME_START) != 0
              if !@io_eof && !start_tag_complete?(str, pos + 1, len)
                compact_io_buffer
                fill_until_start_tag_complete
                str = @str
                len = @len
                pos = @pos
              end
              @tok_start = pos
              @pos = pos + 1
              read_start_tag
              return self
            elsif b1 == 33 # '<!'
              if pos + 3 < len && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45
                if !@io_eof && !str.byteindex("-->", pos + 4)
                  compact_io_buffer
                  fill_until_present("-->")
                  str = @str
                  len = @len
                  pos = @pos
                end
                @tok_start = pos
                @pos = pos + 4
                read_comment
                return self
              elsif pos + 8 < len && str.getbyte(pos + 2) == 91 && str.byteslice(pos + 2, 7) == "[CDATA["
                if !@io_eof && !str.byteindex("]]>", pos + 9)
                  compact_io_buffer
                  fill_until_present("]]>")
                  str = @str
                  len = @len
                  pos = @pos
                end
                @tok_start = pos
                @pos = pos + 9
                read_cdata
                return self
              elsif pos + 8 < len && str.getbyte(pos + 2) == 68 && str.byteslice(pos + 2, 7) == "DOCTYPE"
                if !@io_eof && !doctype_complete?(str, pos + 9, len)
                  compact_io_buffer
                  fill_until_doctype_complete
                  str = @str
                  len = @len
                  pos = @pos
                end
                @tok_start = pos
                @pos = pos + 9
                read_doctype
                return self
              else
                raise_syntax_error("StartTag: invalid element name")
              end
            elsif b1 == 63 # '<?'
              if !@io_eof && !str.byteindex("?>", pos + 2)
                compact_io_buffer
                fill_until_present("?>")
                str = @str
                len = @len
                pos = @pos
              end
              @tok_start = pos
              @pos = pos + 2
              return self if read_pi_or_skip_xmldecl
              str = @str
              len = @len
            else
              raise_syntax_error("StartTag: invalid element name")
            end
          else
            # Instant fast path for indentation whitespace "\n" + spaces before "<" (ZERO C byteindex calls!)
            if b == 10 && @elem_depth > 0
              i = pos + 1
              while i < len && str.getbyte(i) == 32 # ' '
                i += 1
              end
              if i < len && str.getbyte(i) == 60 # '<'
                @pos         = i
                @node_type   = 14
                @cur_depth   = @elem_depth
                @val_start   = pos
                @val_len     = i - pos
                @val_has_cr  = false
                @val_has_amp = false
                @val_str     = nil
                return self
              end
            end

            # Text span: SIMD memchr("<") + O(1) first-byte whitespace check + O(1) watermarks!
            lt = str.byteindex("<", pos)
            if !@io_eof && lt.nil?
              compact_io_buffer
              fill_until_present("<")
              str = @str
              len = @len
              pos = @pos
              lt = str.byteindex("<", pos)
            end
            text_end = lt ? lt : len

            if @elem_depth == 0
              i = pos
              while i < text_end
                cb = str.getbyte(i)
                if cb > 32 || (cb != 32 && cb != 10 && cb != 9 && cb != 13)
                  raise_syntax_error("Extra content at the end of the document")
                end
                i += 1
              end
              @pos = text_end
              next
            end

            # O(1) fast classification: if first byte > 32, it is GUARANTEED TYPE_TEXT (0 scan!)
            if b > 32
              nt = 3 # TYPE_TEXT
            else
              nt = 14 # TYPE_SIGNIFICANT_WHITESPACE
              i = pos
              while i < text_end
                cb = str.getbyte(i)
                if cb > 32 || (cb != 32 && cb != 10 && cb != 9 && cb != 13)
                  nt = 3 # TYPE_TEXT
                  break
                end
                i += 1
              end
            end

            # O(1) Fixnum watermark check for '&' and '\r' (ZERO per-byte scanning!)
            if @next_amp < pos
              @next_amp = str.byteindex("&", pos) || len
            end
            has_amp = @next_amp < text_end

            if @next_cr < pos
              @next_cr = str.byteindex("\r", pos) || len
            end
            has_cr = @next_cr < text_end

            # Slim single-block ivar stores (7 stores instead of 18!)
            @pos         = text_end
            @node_type   = nt
            @cur_depth   = @elem_depth
            @val_start   = pos
            @val_len     = text_end - pos
            @val_has_cr  = has_cr
            @val_has_amp = has_amp
            @val_str     = nil

            if has_amp
              if @ext_entities && (@options & XML::ParseOptions::NOENT) != 0 && splice_external_entity_in_text(pos, text_end)
                str = @str
                len = @len
                next
              end
              if ((@entities || @ext_entities) && (@options & XML::ParseOptions::NOENT) == 0) && emit_internal_entity_ref_in_text(pos, text_end)
                return self
              end
              if @has_unloaded_ext_dtd && emit_unloaded_entity_ref_in_text(pos, text_end)
                return self
              end
              @val_str = decode_text_value_slow
            end

            return self
          end
        end
      end

      private

      def reset_token_none
        @node_type         = TYPE_NONE
        @cur_depth         = 0
        @self_closing      = false
        @name_str          = nil
        @name_colon        = -1
        @ns_resolved       = false
        @attr_has_any      = false
        @attr_parsed       = nil
        @attr_count_cached = -1
        @val_str           = nil
      end

      def current_line
        line_at_byte(@pos)
      end

      def line_at_byte(byte_pos)
        return 1 if byte_pos <= 0 || @str.empty?
        n = 1
        nl = @str.byteindex("\n", 0)
        while nl && nl < byte_pos
          n += 1
          nl = @str.byteindex("\n", nl + 1)
        end
        n
      end

      def current_column
        return 0 if @pos <= 0 || @str.empty?
        last_nl = -1
        nl = @str.byteindex("\n", 0)
        while nl && nl < @pos
          last_nl = nl
          nl = @str.byteindex("\n", nl + 1)
        end
        @pos - (last_nl + 1)
      end

      # --- Input & Encoding Setup ---
      def initialize_input
        @state = 2
        @xml_version = "1.0"

        if @is_io
          while !@io_eof && @raw_buf.bytesize < 4
            fill_io_raw_once
          end
          if @raw_buf.bytesize == 0
            @reported_encoding ||= "UTF-8"
            @str = ""
            @len = 0
            @pos = 0
            @next_amp = 0
            @next_cr  = 0
            return
          end
          while !@io_eof && @raw_buf.bytesize >= 2 && @raw_buf.getbyte(0) == 60 && @raw_buf.getbyte(1) == 63 && !@raw_buf.byteindex("?>")
            fill_io_raw_once
          end
          setup_encoding_from_bytes(@raw_buf, true)
          decode_io_raw_buf
        else
          raw = @mem_raw
          @mem_raw = nil
          if raw.nil? || raw.bytesize == 0
            @reported_encoding ||= "UTF-8"
            @str = ""
            @len = 0
            @pos = 0
            @next_amp = 0
            @next_cr  = 0
            return
          end
          setup_encoding_from_bytes(raw, false)
        end

        @next_amp = @str.byteindex("&") || @len
        @next_cr  = @str.byteindex("\r") || @len

        # Skip leading XML declaration if present at byte 0
        if @len >= 5 && @str.getbyte(0) == 60 && @str.getbyte(1) == 63 &&
            @str.getbyte(2) == 120 && @str.getbyte(3) == 109 && @str.getbyte(4) == 108
          b5 = @len > 5 ? @str.getbyte(5) : -1
          if b5 == 32 || b5 == 9 || b5 == 10 || b5 == 13
            close = @str.byteindex("?>", 6)
            if close
              decl = @str.byteslice(6, close - 6)
              if (m = /version\s*=\s*(['"])([^'"]+)\1/.match(decl))
                @xml_version = m[2]
              end
              @pos = close + 2
            end
          end
        end
      end

      def setup_encoding_from_bytes(bytes, is_io)
        blen = bytes.bytesize
        b0 = bytes.getbyte(0)
        b1 = blen > 1 ? bytes.getbyte(1) : -1
        b2 = blen > 2 ? bytes.getbyte(2) : -1

        bom_enc = nil
        bom_skip = 0
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          bom_enc = Encoding::UTF_8
          bom_skip = 3
        elsif b0 == 0xFF && b1 == 0xFE
          if blen >= 4 && bytes.getbyte(2) == 0 && bytes.getbyte(3) == 0
            bom_enc = Encoding::UTF_32LE
            bom_skip = 4
          else
            bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && b1 == 0xFF
          bom_enc = Encoding::UTF_16BE
          bom_skip = 2
        elsif b0 == 0 && b1 == 0 && blen >= 4 && bytes.getbyte(2) == 0xFE && bytes.getbyte(3) == 0xFF
          bom_enc = Encoding::UTF_32BE
          bom_skip = 4
        elsif b0 == 0x3C && b1 == 0x00
          bom_enc = Encoding::UTF_16LE
        elsif b0 == 0x00 && b1 == 0x3C
          bom_enc = Encoding::UTF_16BE
        end

        work = bom_skip > 0 ? bytes.byteslice(bom_skip, blen - bom_skip) : bytes
        @raw_buf = work if is_io

        decl_enc = sniff_xml_decl_encoding(work)
        @reported_encoding = if @explicit_encoding
          @explicit_encoding
        elsif decl_enc
          decl_enc
        else
          "UTF-8"
        end

        src_enc = if @explicit_encoding
          EncodingHandler.resolve_encoding(@explicit_encoding) || Encoding::UTF_8
        elsif decl_enc
          EncodingHandler.resolve_encoding(decl_enc) || Encoding::UTF_8
        elsif bom_enc
          bom_enc
        else
          Encoding::UTF_8
        end
        @stream_enc = src_enc

        unless is_io
          if src_enc == Encoding::UTF_8 && work.encoding == Encoding::UTF_8 && work.valid_encoding?
            @str = work
            @len = work.bytesize
            @pos = 0
            return
          end

          if work.encoding == Encoding::UTF_8 && work.valid_encoding? && src_enc != Encoding::ISO_8859_1
            @str = work
            @len = work.bytesize
            @pos = 0
            return
          end

          s = work.encoding == src_enc ? work : work.dup.force_encoding(src_enc)
          @str = if src_enc == Encoding::UTF_8
            s.valid_encoding? ? s : raise_syntax_error("Input is not proper UTF-8, indicate encoding !")
          else
            s.encode(Encoding::UTF_8)
          end
          @len = @str.bytesize
          @pos = 0
        end
      end

      def sniff_xml_decl_encoding(str)
        slen = str.bytesize
        return nil unless slen > 10
        return nil unless str.getbyte(0) == 60 && str.getbyte(1) == 63
        return nil unless str.getbyte(2) == 120 && str.getbyte(3) == 109 && str.getbyte(4) == 108

        b5 = str.getbyte(5)
        return nil unless b5 == 32 || b5 == 9 || b5 == 10 || b5 == 13

        close = str.byteindex("?>", 6)
        return nil unless close

        decl = str.byteslice(6, close - 6)
        idx = decl.byteindex("encoding")
        return nil unless idx

        p = idx + 8
        dlen = decl.bytesize
        tbl = CHAR_CLASS
        while p < dlen && (tbl[decl.getbyte(p)] & MASK_WS) != 0
          p += 1
        end
        return nil unless p < dlen && decl.getbyte(p) == 61
        p += 1
        while p < dlen && (tbl[decl.getbyte(p)] & MASK_WS) != 0
          p += 1
        end
        return nil unless p < dlen

        q = decl.getbyte(p)
        return nil unless q == 34 || q == 39
        p += 1
        qend = decl.byteindex(q == 34 ? '"' : "'", p)
        return nil unless qend

        decl.byteslice(p, qend - p)
      end

      # --- Streaming IO Buffer Helpers ---
      def fill_io_raw_once
        return if @io_eof

        chunk = begin
          if @io_use_partial
            @io.readpartial(16384)
          else
            arity = @io.method(:read).arity
            arity == 0 ? @io.read : @io.read(16384)
          end
        rescue StandardError
          # Match libxml2's noko_io_read: StandardError (e.g. EOFError, RangeError)
          # stops reading as EOF/read error; non-StandardError Exceptions propagate.
          @io_eof = true
          return
        end

        if chunk.nil? || (chunk.is_a?(String) && chunk.empty?)
          @io_eof = true
          return
        end

        unless chunk.is_a?(String)
          @io_eof = true
          return
        end

        if chunk.encoding == Encoding::ASCII_8BIT
          @raw_buf << chunk
        else
          @raw_buf << chunk.b
        end
      end

      def decode_io_raw_buf
        raw = @raw_buf
        rlen = raw.bytesize
        return if rlen == 0

        enc = @stream_enc || Encoding::UTF_8
        if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
          take = rlen
          unless @io_eof
            tail = incomplete_utf8_tail_bytes(raw, rlen)
            take = rlen - tail
            return if take == 0
          end
          slice = take == rlen ? raw : raw.byteslice(0, take)
          @raw_buf = take == rlen ? String.new(encoding: Encoding::ASCII_8BIT) : raw.byteslice(take, rlen - take)
          s = slice.force_encoding(Encoding::UTF_8)
          unless s.valid_encoding?
            raise_syntax_error("Input is not proper UTF-8, indicate encoding !")
          end
        else
          ec = (@enc_conv ||= Encoding::Converter.new(enc, Encoding::UTF_8))
          s = String.new("", encoding: Encoding::UTF_8)
          loop do
            res = ec.primitive_convert(@raw_buf, s, nil, nil, partial_input: !@io_eof)
            if res == :finished || res == :source_buffer_empty
              break
            elsif res == :destination_buffer_full
              next
            else
              raise_syntax_error("Input is not proper #{enc.name}, indicate encoding !")
            end
          end
          return if s.empty?
        end

        if @len == 0
          @str = s
          @len = s.bytesize
          @pos = 0
        else
          @str = @str.frozen? ? (@str + s) : (@str << s)
          @len = @str.bytesize
        end
        @next_amp = @str.byteindex("&", @pos) || @len
        @next_cr  = @str.byteindex("\r", @pos) || @len
      end

      def fill_io_buffer(read_all)
        while !@io_eof
          before = @len
          fill_io_raw_once
          decode_io_raw_buf
          break if !read_all && @len > before
        end
      end

      def fill_until_present(needle)
        while !@io_eof && !@str.byteindex(needle, @pos)
          fill_io_raw_once
          decode_io_raw_buf
        end
      end

      def fill_until_start_tag_complete
        while !@io_eof && !start_tag_complete?(@str, @pos + 1, @len)
          fill_io_raw_once
          decode_io_raw_buf
        end
      end

      def fill_until_doctype_complete
        while !@io_eof && !doctype_complete?(@str, @pos + 9, @len)
          fill_io_raw_once
          decode_io_raw_buf
        end
      end

      def compact_io_buffer
        return unless @is_io && @pos > 65536

        d = 0
        while d < @elem_depth
          if (@attr_any_stack[d] & 1) != 0 && @attr_str_stack[d].equal?(@str)
            s = @attr_start_stack[d]
            e = @attr_end_stack[d]
            @attr_str_stack[d] = @str.byteslice(s, e - s)
            @attr_start_stack[d] = 0
            @attr_end_stack[d] = e - s
          end
          d += 1
        end

        cut = @pos
        @str = @str.byteslice(cut, @len - cut)
        @len = @str.bytesize
        @pos = 0
        @next_amp = @str.byteindex("&", 0) || @len
        @next_cr  = @str.byteindex("\r", 0) || @len
        @attr_hint_key = nil
        @attr_hint_pos = 0
        @validated_until -= cut
        @validated_until = 0 if @validated_until < 0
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

      def start_tag_complete?(str, pos, len)
        i = pos
        quote = 0
        while i < len
          b = str.getbyte(i)
          if quote != 0
            quote = 0 if b == quote
          elsif b == 34 || b == 39
            quote = b
          elsif b == 62
            return true
          end
          i += 1
        end
        false
      end

      def doctype_complete?(str, pos, len)
        i = pos
        in_subset = false
        quote = 0
        while i < len
          b = str.getbyte(i)
          if quote != 0
            quote = 0 if b == quote
          elsif in_subset && b == 60 && i + 3 < len && str.getbyte(i + 1) == 33 && str.getbyte(i + 2) == 45 && str.getbyte(i + 3) == 45
            close = str.byteindex("-->", i + 4)
            return false unless close
            i = close + 3
            next
          elsif in_subset && b == 60 && i + 1 < len && str.getbyte(i + 1) == 63
            close = str.byteindex("?>", i + 2)
            return false unless close
            i = close + 2
            next
          elsif b == 34 || b == 39
            quote = b
          elsif in_subset
            in_subset = false if b == 93
          elsif b == 91
            in_subset = true
          elsif b == 62
            return true
          end
          i += 1
        end
        false
      end

      # --- Start Tag Scanning (single-pass name+key1, instant attr-less fast path, 0 allocs!) ---
      def read_start_tag
        str = @str
        len = @len
        table = CHAR_CLASS
        pos = @pos

        ns = pos
        key1 = 1
        name_colon = -1
        ascii = true
        while pos < len
          b = str.getbyte(pos)
          break unless (b >= 97 && b <= 122) || (table[b] & MASK_NAME_CHAR) != 0
          name_colon = pos - ns if name_colon < 0 && b == 58
          if b >= 128
            ascii = false
          elsif pos - ns < 8
            key1 = (key1 << 7) | b
          end
          pos += 1
        end
        nl = pos - ns
        if nl == 0
          raise_syntax_error("StartTag: invalid element name")
        end

        if @elem_depth == 0
          if @has_root
            raise_syntax_error("Extra content at the end of the document")
          end
          @has_root = true
        elsif @elem_depth >= @max_depth
          @pos = pos + 1
          raise_syntax_error("Excessive depth in document: #{@max_depth}, use XML_PARSE_HUGE option", code: 114, domain: 1)
        end

        # Instant fast path for attribute-less start tags like <name>, <email>, <items>, <title>, <quantity> (~50% of all tags!)
        if @default_xmlns.nil? && pos < len && str.getbyte(pos) == 62 # '>'
          qname = if ascii && nl <= 8
            @name_pool[key1] || (@name_pool[key1] = -str.byteslice(ns, nl))
          else
            intern_slice_long(str, ns, nl)
          end
          d = @elem_depth
          @pos                  = pos + 1
          @tok_end              = pos + 1
          @node_type            = 1
          @cur_depth            = d
          @self_closing         = false
          @name_str             = qname
          @name_colon           = name_colon
          @ns_resolved          = false
          @attr_has_any         = false
          @qname_stack[d]    = qname
          @attr_any_stack[d] = (name_colon << 1)
          @elem_depth           = d + 1
          return
        end

        new_depth = @elem_depth + 1
        attr_start = pos
        attr_end = pos
        has_any_attr = false
        self_closing = false
        scope_pushed = false
        first_xmlns_key = nil
        seen_xmlns_map = nil

        while pos < len
          b = str.getbyte(pos)
          ws_seen = false
          while b <= 32 && (b == 32 || b == 10 || b == 9 || b == 13)
            ws_seen = true
            pos += 1
            break if pos >= len
            b = str.getbyte(pos)
          end
          break if pos >= len

          if b == 62 # '>'
            attr_end = pos
            pos += 1
            break
          elsif b == 47 # '/'
            if pos + 1 < len && str.getbyte(pos + 1) == 62
              attr_end = pos
              pos += 2
              self_closing = true
              break
            else
              raise_syntax_error("expected '>'")
            end
          end

          if !ws_seen && has_any_attr
            raise_syntax_error("attributes construct error")
          end

          ans = pos
          while pos < len
            ab = str.getbyte(pos)
            break unless (ab >= 97 && ab <= 122) || (table[ab] & MASK_NAME_CHAR) != 0
            pos += 1
          end
          anl = pos - ans
          if anl == 0
            raise_syntax_error("attributes construct error")
          end

          if pos < len && str.getbyte(pos) != 61
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
            unless pos < len && str.getbyte(pos) == 61
              raise_syntax_error("Specification mandates value for attribute")
            end
          elsif pos >= len
            raise_syntax_error("Specification mandates value for attribute")
          end
          pos += 1
          if pos < len && str.getbyte(pos) <= 32
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
          end
          if pos >= len
            raise_syntax_error("AttValue: \" or ' expected")
          end

          q = str.getbyte(pos)
          unless q == 34 || q == 39
            raise_syntax_error("AttValue: \" or ' expected")
          end
          pos += 1
          vs = pos
          while pos < len && str.getbyte(pos) != q
            pos += 1
          end
          if pos >= len
            raise_syntax_error("AttValue: quote expected")
          end
          qend = pos
          has_any_attr = true

          # Inline check for 'xml' (120, 109, 108) so xlink:href NEVER calls handle_xml_attr!
          if anl >= 5 && str.getbyte(ans) == 120 && str.getbyte(ans + 1) == 109 && str.getbyte(ans + 2) == 108
            if str.getbyte(ans + 3) == 110 && str.getbyte(ans + 4) == 115 && (anl == 5 || str.getbyte(ans + 5) == 58)
              xkey = intern_slice(str, ans, anl)
              if first_xmlns_key.nil?
                first_xmlns_key = xkey
              elsif first_xmlns_key == xkey || (seen_xmlns_map && seen_xmlns_map[xkey])
                raise_syntax_error("Attribute #{xkey} redefined")
              else
                (seen_xmlns_map ||= { first_xmlns_key => true })[xkey] = true
              end
            end
            if handle_xml_attr(str, ans, anl, vs, qend, new_depth)
              scope_pushed = true
            end
          end

          pos = qend + 1
        end

        if pos > len || (pos == len && str.getbyte(len - 1) != 62)
          raise_syntax_error("Couldn't find end of Start Tag")
        end

        qname = if ascii && nl <= 8
          @name_pool[key1] || (@name_pool[key1] = -str.byteslice(ns, nl))
        else
          intern_slice_long(str, ns, nl)
        end

        if @default_xmlns && (dlist = @default_xmlns[qname])
          di = 0
          while di < dlist.length
            dkey = dlist[di]
            dval = dlist[di + 1]
            already = (first_xmlns_key == dkey) || (seen_xmlns_map && seen_xmlns_map[dkey])
            unless already
              if dkey == "xmlns"
                @ns_prefixes << nil
                @ns_uris     << dval
                @ns_depths   << new_depth
                @default_ns_uri = dval.empty? ? nil : dval
                scope_pushed = true
                has_any_attr = true
              elsif dkey.start_with?("xmlns:")
                pref = -dkey.byteslice(6, dkey.bytesize - 6)
                @ns_prefixes << pref
                @ns_uris     << dval
                @ns_depths   << new_depth
                scope_pushed = true
                has_any_attr = true
              end
            end
            di += 2
          end
        end

        @scope_top_depth = new_depth if scope_pushed

        @pos               = pos
        @tok_end           = pos
        @node_type         = 1
        @cur_depth         = @elem_depth
        @self_closing      = self_closing
        @name_str          = qname
        @name_colon        = name_colon
        @ns_resolved       = false
        @attr_src_str      = str
        @attr_start        = attr_start
        @attr_end          = attr_end
        @attr_has_any      = has_any_attr
        @attr_parsed       = nil
        @attr_count_cached = -1

        if self_closing
          @pending_pop_depth = new_depth if scope_pushed
        else
          d = @elem_depth
          @qname_stack[d]    = qname
          @attr_any_stack[d] = (name_colon << 1) | (has_any_attr ? 1 : 0)
          if has_any_attr
            @attr_str_stack[d]   = str
            @attr_start_stack[d] = attr_start
            @attr_end_stack[d]   = attr_end
          end
          @elem_depth          = new_depth
        end
      end

      def handle_xml_attr(str, ans, anl, vs, qend, new_depth)
        return false unless str.getbyte(ans + 1) == 109 && str.getbyte(ans + 2) == 108 # 'xml'

        b3 = str.getbyte(ans + 3)
        b4 = str.getbyte(ans + 4)
        if b3 == 110 && b4 == 115 # 'xmlns'
          if anl == 5
            val = normalize_attr_span_slow(str, vs, qend)
            @ns_prefixes << nil
            @ns_uris     << val
            @ns_depths   << new_depth
            @default_ns_uri = val.empty? ? nil : val
            return true
          elsif str.getbyte(ans + 5) == 58 # 'xmlns:'
            return false if anl == 6 # malformed "xmlns:"
            pref = -str.byteslice(ans + 6, anl - 6)
            val = normalize_attr_span_slow(str, vs, qend)
            return false if pref == "xml" && val != XML_NS_URI
            return false if pref == "xmlns" || val.empty?
            @ns_prefixes << pref
            @ns_uris     << val
            @ns_depths   << new_depth
            return true
          end
        elsif b3 == 58 && anl == 8 # 'xml:'
          if b4 == 108 && str.getbyte(ans + 5) == 97 && str.getbyte(ans + 6) == 110 && str.getbyte(ans + 7) == 103
            val = normalize_attr_span_slow(str, vs, qend)
            @lang_vals   << val
            @lang_depths << new_depth
            @cur_lang = val
            return true
          elsif b4 == 98 && str.getbyte(ans + 5) == 97 && str.getbyte(ans + 6) == 115 && str.getbyte(ans + 7) == 101
            val = normalize_attr_span_slow(str, vs, qend)
            resolved = resolve_base_uri(@cur_base, val)
            @base_vals   << resolved
            @base_depths << new_depth
            @cur_base = resolved
            return true
          end
        end
        false
      end

      # --- End Tag Scanning (direct expected-length + '>' fast path: ZERO CHAR_CLASS lookups!) ---
      def read_end_tag
        str = @str
        len = @len
        ns = @pos

        if @elem_depth > 0
          top_idx = @elem_depth - 1
          expected = @qname_stack[top_idx]
          elen = expected.bytesize
          end_pos = ns + elen
          if end_pos < len && str.getbyte(end_pos) == 62 # '>'
            k = 0
            match = true
            while k < elen
              if str.getbyte(ns + k) != expected.getbyte(k)
                match = false
                break
              end
              k += 1
            end
            if match
              closing_depth = @elem_depth
              stack_state = @attr_any_stack[top_idx]
              has_any = (stack_state & 1) != 0
              @pos          = end_pos + 1
              @tok_end      = end_pos + 1
              @node_type    = 15
              @cur_depth    = top_idx
              @self_closing = false
              @name_str     = expected
              @name_colon   = stack_state >> 1
              @ns_resolved  = false
              @attr_has_any = has_any
              if has_any
                @attr_src_str      = @attr_str_stack[top_idx]
                @attr_start        = @attr_start_stack[top_idx]
                @attr_end          = @attr_end_stack[top_idx]
                @attr_parsed       = nil
                @attr_count_cached = -1
              end
              @pending_pop_depth = closing_depth if @scope_top_depth == closing_depth
              @elem_depth        = top_idx
              return
            end
          end
        end

        read_end_tag_slow(str, len, ns)
      end

      def read_end_tag_slow(str, len, ns)
        table = CHAR_CLASS
        pos = ns
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        nl = pos - ns

        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end

        unless pos < len && str.getbyte(pos) == 62
          raise_syntax_error("expected '>'")
        end
        pos += 1

        if @elem_depth == 0
          raise_syntax_error("Extra content at the end of the document")
        end

        top_idx = @elem_depth - 1
        expected = @qname_stack[top_idx]
        if expected.bytesize != nl
          closing = str.byteslice(ns, nl)
          raise_syntax_error("Opening and ending tag mismatch: #{expected} and #{closing}")
        end
        k = 0
        while k < nl
          if str.getbyte(ns + k) != expected.getbyte(k)
            closing = str.byteslice(ns, nl)
            raise_syntax_error("Opening and ending tag mismatch: #{expected} and #{closing}")
          end
          k += 1
        end

        closing_depth = @elem_depth
        stack_state = @attr_any_stack[top_idx]
        has_any = (stack_state & 1) != 0
        @pos               = pos
        @tok_end           = pos
        @node_type         = 15
        @cur_depth         = top_idx
        @self_closing      = false
        @name_str          = expected
        @name_colon        = stack_state >> 1
        @ns_resolved       = false
        @attr_has_any      = has_any
        if has_any
          @attr_src_str      = @attr_str_stack[top_idx]
          @attr_start        = @attr_start_stack[top_idx]
          @attr_end          = @attr_end_stack[top_idx]
          @attr_parsed       = nil
          @attr_count_cached = -1
        end

        @pending_pop_depth = closing_depth if @scope_top_depth == closing_depth
        @elem_depth        = top_idx
      end

      def read_comment
        str = @str
        start = @pos
        close = str.byteindex("-->", start)
        raise_syntax_error("Comment not terminated") unless close

        dh = str.byteindex("--", start)
        raise_syntax_error("Double hyphen within comment") if dh && dh < close

        @pos          = close + 3
        @tok_end      = @pos
        @node_type    = TYPE_COMMENT
        @cur_depth    = @elem_depth
        @val_start    = start
        @val_len      = close - start
        @val_has_cr   = (@next_cr < close)
        @val_has_amp  = false
        @val_str      = nil
      end

      def read_cdata
        str = @str
        start = @pos
        close = str.byteindex("]]>", start)
        raise_syntax_error("Sequence ']]>' not found") unless close

        @pos          = close + 3
        @tok_end      = @pos
        @node_type    = TYPE_CDATA
        @cur_depth    = @elem_depth
        @val_start    = start
        @val_len      = close - start
        @val_has_cr   = (@next_cr < close)
        @val_has_amp  = false
        @val_str      = nil
      end

      def read_pi_or_skip_xmldecl
        str = @str
        len = @len
        table = CHAR_CLASS
        pos = @pos

        ns = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        nl = pos - ns
        raise_syntax_error("ParsePI: PI target expected") if nl == 0

        close = str.byteindex("?>", pos)
        raise_syntax_error("ParsePI: PI never end ...") unless close

        dstart = pos
        while dstart < close && (table[str.getbyte(dstart)] & MASK_WS) != 0
          dstart += 1
        end

        @pos = close + 2
        @tok_end = @pos
        target = intern_slice(str, ns, nl)
        if target.casecmp?("xml")
          raise_syntax_error("XML declaration allowed only at the start of the document")
        end

        @node_type   = TYPE_PROCESSING_INSTRUCTION
        @cur_depth   = @elem_depth
        @name_start  = ns
        @name_len    = nl
        @name_str    = target
        @val_start   = dstart
        @val_len     = (pos == close) ? -1 : (close - dstart)
        @val_has_cr  = (@next_cr < close)
        @val_has_amp = false
        @val_str     = nil
        true
      end

      def read_doctype
        str = @str
        len = @len
        table = CHAR_CLASS
        pos = @pos

        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        ns = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        nl = pos - ns

        in_subset = false
        quote = 0
        sys_id = nil
        closed = false
        while pos < len
          b = str.getbyte(pos)
          if quote != 0
            quote = 0 if b == quote
          elsif b == 34 || b == 39
            quote = b
          elsif in_subset
            if b == 93
              in_subset = false
            elsif b == 60 && pos + 3 < len && str.getbyte(pos + 1) == 33 && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45 # '<!--'
              close = str.byteindex("-->", pos + 4)
              pos = close ? close + 3 : len
              next
            elsif b == 60 && pos + 1 < len && str.getbyte(pos + 1) == 63 # '<?'
              close = str.byteindex("?>", pos + 2)
              pos = close ? close + 2 : len
              next
            elsif b == 60 && pos + 9 < len && str.byteslice(pos, 8) == "<!ENTITY" && (table[str.getbyte(pos + 8)] & MASK_WS) != 0
              pos = parse_dtd_entity(str, pos + 9, len, nil)
              next
            elsif b == 60 && pos + 10 < len && str.byteslice(pos, 9) == "<!ATTLIST" && (table[str.getbyte(pos + 9)] & MASK_WS) != 0
              pos = parse_dtd_attlist(str, pos + 10, len)
              next
            elsif b == 37 # '%' PE reference in internal subset
              pos = expand_reader_pe(str, pos + 1, len)
              next
            end
          elsif b == 91
            in_subset = true
          elsif b == 83 && pos + 6 < len && str.byteslice(pos, 6) == "SYSTEM"
            p2 = pos + 6
            while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
              p2 += 1
            end
            if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
              qc = str.getbyte(p2) == 34 ? '"' : "'"
              qe = str.byteindex(qc, p2 + 1)
              if qe
                sys_id = str.byteslice(p2 + 1, qe - p2 - 1)
                pos = qe + 1
                next
              end
            end
          elsif b == 80 && pos + 6 < len && str.byteslice(pos, 6) == "PUBLIC"
            p2 = pos + 6
            while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
              p2 += 1
            end
            if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
              qc = str.getbyte(p2) == 34 ? '"' : "'"
              qe = str.byteindex(qc, p2 + 1)
              if qe
                p2 = qe + 1
                while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
                  p2 += 1
                end
                if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
                  qc2 = str.getbyte(p2) == 34 ? '"' : "'"
                  qe2 = str.byteindex(qc2, p2 + 1)
                  if qe2
                    sys_id = str.byteslice(p2 + 1, qe2 - p2 - 1)
                    pos = qe2 + 1
                    next
                  end
                end
              end
            end
          elsif b == 62
            pos += 1
            closed = true
            break
          end
          pos += 1
        end

        if !closed || nl == 0
          raise_syntax_error("DOCTYPE improperly terminated")
        end

        if sys_id && !sys_id.empty?
          loaded = if (@options & (XML::ParseOptions::DTDLOAD | XML::ParseOptions::DTDVALID)) != 0
            load_external_dtd_entities(sys_id)
          else
            false
          end
          @has_unloaded_ext_dtd = true unless loaded
        end

        @pos        = pos
        @tok_end    = pos
        @node_type  = TYPE_DOCUMENT_TYPE
        @cur_depth  = @elem_depth
        @name_start = ns
        @name_len   = nl
        @name_str   = nil
      end

      def _resolve_local_system_id(system_id, base_hint = nil)
        return nil if system_id.nil? || system_id.empty?
        if (@options & XML::ParseOptions::NONET) != 0 &&
            system_id.match?(/\A[a-zA-Z][a-zA-Z0-9+.-]*:\/\//) &&
            !system_id.start_with?("file://")
          return nil
        end

        path = system_id.start_with?("file://") ? system_id.delete_prefix("file://") : system_id
        return path if File.file?(path)

        base = base_hint || @url
        if base && !base.empty?
          base_dir = if base.end_with?("/") || File.directory?(base)
            base
          else
            File.dirname(base)
          end
          candidate = File.expand_path(path, base_dir)
          return candidate if File.file?(candidate)
        end

        nil
      end

      def load_external_dtd_entities(sys_id)
        path = _resolve_local_system_id(sys_id)
        return false unless path

        dtd_text = File.read(path, encoding: Encoding::UTF_8)
        dtd_len = dtd_text.bytesize
        dtd_dir = File.dirname(path)
        p = 0
        while (idx = dtd_text.byteindex("<!ENTITY", p))
          after = idx + 8
          if after < dtd_len && (CHAR_CLASS[dtd_text.getbyte(after)] & MASK_WS) != 0
            p = parse_dtd_entity(dtd_text, after + 1, dtd_len, dtd_dir)
          else
            p = after
          end
        end
        true
      rescue StandardError
        false
      end

      def reclassify_ws_span(str, pos, amp)
        wi = pos
        while wi < amp
          wb = str.getbyte(wi)
          return if wb > 32 || (wb != 32 && wb != 10 && wb != 9 && wb != 13)
          wi += 1
        end
        @node_type = TYPE_SIGNIFICANT_WHITESPACE
      end

      def emit_internal_entity_ref_in_text(pos, text_end)
        str = @str
        amp = @next_amp
        entities = @entities
        ext_entities = @ext_entities
        while amp && amp < text_end
          semi = str.byteindex(";", amp + 1)
          if semi && semi < text_end && semi > amp + 1
            ref_start = amp + 1
            ref_len = semi - ref_start
            if str.getbyte(ref_start) != 35 # '#'
              ename = str.byteslice(ref_start, ref_len)
              if (entities && entities.key?(ename)) || (ext_entities && ext_entities.key?(ename))
                if amp > pos
                  @pos = amp
                  @val_len = amp - pos
                  reclassify_ws_span(str, pos, amp)
                  @val_str = decode_text_value_slow
                  return true
                else
                  @pos = semi + 1
                  @tok_end = @pos
                  @node_type = TYPE_ENTITY_REFERENCE
                  @cur_depth = @elem_depth
                  @name_str  = ename
                  @val_str   = nil
                  @val_len   = -1
                  return true
                end
              end
            end
          end
          amp = str.byteindex("&", amp + 1)
        end
        false
      end

      def emit_unloaded_entity_ref_in_text(pos, text_end)
        str = @str
        amp = @next_amp
        entities = @entities
        ext_entities = @ext_entities
        while amp && amp < text_end
          semi = str.byteindex(";", amp + 1)
          if semi && semi < text_end && semi - amp <= 64
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && str.getbyte(ref_start) != 35 # '#'
              ename = str.byteslice(ref_start, ref_len)
              if !PREDEFINED.key?(ename) && !(entities && entities.key?(ename)) && !(ext_entities && ext_entities.key?(ename))
                if amp > pos
                  @pos = amp
                  @val_len = amp - pos
                  reclassify_ws_span(str, pos, amp)
                  @val_str = decode_text_value_slow
                  return true
                else
                  @pos = semi + 1
                  @tok_end = @pos
                  err = XML::SyntaxError.new("Entity '#{ename}' not defined", line: current_line, column: current_column, level: 1)
                  errs = self.errors
                  errs << err if errs.is_a?(Array)
                  @node_type = TYPE_ENTITY_REFERENCE
                  @cur_depth = @elem_depth
                  @name_str  = ename
                  @val_str   = nil
                  @val_len   = 0
                  return true
                end
              end
            end
          end
          amp = str.byteindex("&", amp + 1)
        end
        false
      end

      def parse_dtd_entity(str, pos, len, base_dir)
        table = CHAR_CLASS
        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        is_param = false
        if pos < len && str.getbyte(pos) == 37
          is_param = true
          pos += 1
          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
        end
        ns = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        ename = pos > ns ? str.byteslice(ns, pos - ns) : nil
        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        if ename && is_param && pos < len
          q = str.getbyte(pos)
          if q == 34 || q == 39
            qend = str.byteindex(q == 34 ? '"' : "'", pos + 1)
            if qend
              raw_v = str.byteslice(pos + 1, qend - pos - 1)
              (@param_entities ||= {})[ename] ||= XmlParser._expand_entity_value_charrefs(raw_v)
              pos = qend + 1
            end
          end
        elsif ename && !is_param && pos < len
          q = str.getbyte(pos)
          if q == 34 || q == 39
            qend = str.byteindex(q == 34 ? '"' : "'", pos + 1)
            if qend
              raw_v = str.byteslice(pos + 1, qend - pos - 1)
              (@entities ||= {})[ename] ||= XmlParser._expand_entity_value_charrefs(raw_v)
              pos = qend + 1
            end
          elsif pos + 6 < len && str.byteslice(pos, 6) == "SYSTEM"
            p2 = pos + 6
            while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
              p2 += 1
            end
            if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
              qc = str.getbyte(p2) == 34 ? '"' : "'"
              qe = str.byteindex(qc, p2 + 1)
              if qe
                (@ext_entities ||= {})[ename] ||= [str.byteslice(p2 + 1, qe - p2 - 1), base_dir]
                pos = qe + 1
              end
            end
          elsif pos + 6 < len && str.byteslice(pos, 6) == "PUBLIC"
            p2 = pos + 6
            while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
              p2 += 1
            end
            if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
              qc = str.getbyte(p2) == 34 ? '"' : "'"
              qe = str.byteindex(qc, p2 + 1)
              if qe
                p2 = qe + 1
                while p2 < len && (table[str.getbyte(p2)] & MASK_WS) != 0
                  p2 += 1
                end
                if p2 < len && (str.getbyte(p2) == 34 || str.getbyte(p2) == 39)
                  qc2 = str.getbyte(p2) == 34 ? '"' : "'"
                  qe2 = str.byteindex(qc2, p2 + 1)
                  if qe2
                    (@ext_entities ||= {})[ename] ||= [str.byteslice(p2 + 1, qe2 - p2 - 1), base_dir]
                    pos = qe2 + 1
                  end
                end
              end
            end
          end
        end
        gt = str.byteindex(">", pos)
        gt ? gt + 1 : len
      end

      def expand_reader_pe(str, pos, len, depth = 0)
        table = CHAR_CLASS
        ns = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        ename = pos > ns ? str.byteslice(ns, pos - ns) : nil
        pos += 1 if pos < len && str.getbyte(pos) == 59 # ';'
        if ename && @param_entities && (pe_val = @param_entities[ename]) && depth < 40
          parse_dtd_fragment_str(pe_val, depth + 1)
        end
        pos
      end

      def parse_dtd_fragment_str(fstr, depth)
        flen = fstr.bytesize
        table = CHAR_CLASS
        p = 0
        while p < flen
          b = fstr.getbyte(p)
          if b == 60 && p + 3 < flen && fstr.byteslice(p, 4) == "<!--"
            c = fstr.byteindex("-->", p + 4)
            p = c ? c + 3 : flen
          elsif b == 60 && p + 9 < flen && fstr.byteslice(p, 8) == "<!ENTITY" && (table[fstr.getbyte(p + 8)] & MASK_WS) != 0
            p = parse_dtd_entity(fstr, p + 9, flen, nil)
          elsif b == 60 && p + 10 < flen && fstr.byteslice(p, 9) == "<!ATTLIST" && (table[fstr.getbyte(p + 9)] & MASK_WS) != 0
            p = parse_dtd_attlist(fstr, p + 10, flen)
          elsif b == 37
            p = expand_reader_pe(fstr, p + 1, flen, depth)
          else
            p += 1
          end
        end
      end

      def parse_dtd_attlist(str, pos, len)
        table = CHAR_CLASS
        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        ens = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        elem_name = pos > ens ? str.byteslice(ens, pos - ens) : nil
        return (str.byteindex(">", pos) || (len - 1)) + 1 unless elem_name

        while pos < len
          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= len
          if str.getbyte(pos) == 62 # '>'
            return pos + 1
          end

          ans = pos
          while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
            pos += 1
          end
          aname = pos > ans ? str.byteslice(ans, pos - ans) : nil
          break unless aname
          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= len

          is_non_cdata = false
          if str.getbyte(pos) == 40 # '('
            is_non_cdata = true
            rp = str.byteindex(")", pos)
            pos = rp ? rp + 1 : len
          else
            ts = pos
            while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
              pos += 1
            end
            tname = str.byteslice(ts, pos - ts)
            is_non_cdata = (tname != "CDATA")
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
            if tname == "NOTATION" && pos < len && str.getbyte(pos) == 40
              rp = str.byteindex(")", pos)
              pos = rp ? rp + 1 : len
            end
          end

          if is_non_cdata
            ((@attlist_non_cdata ||= {})[elem_name] ||= {})[aname] = true
          end

          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= len

          def_val = nil
          if str.getbyte(pos) == 35 # '#'
            pos += 1
            ks = pos
            while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
              pos += 1
            end
            kw = str.byteslice(ks, pos - ks)
            if kw == "FIXED"
              while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
                pos += 1
              end
              if pos < len && ((q = str.getbyte(pos)) == 34 || q == 39)
                qend = str.byteindex(q == 34 ? '"' : "'", pos + 1)
                if qend
                  def_val = str.byteslice(pos + 1, qend - pos - 1)
                  pos = qend + 1
                end
              end
            end
          elsif (q = str.getbyte(pos)) == 34 || q == 39
            qend = str.byteindex(q == 34 ? '"' : "'", pos + 1)
            if qend
              def_val = str.byteslice(pos + 1, qend - pos - 1)
              pos = qend + 1
            end
          end

          if def_val && (aname == "xmlns" || aname.start_with?("xmlns:"))
            dlist = ((@default_xmlns ||= {})[elem_name] ||= [])
            dlist << aname << def_val
          end
        end

        gt = str.byteindex(">", pos)
        gt ? gt + 1 : len
      end

      def splice_external_entity_in_text(pos, text_end)
        return false if (@options & XML::ParseOptions::NOENT) == 0
        return false if @ext_entity_depth >= 40

        str = @str
        scan = pos
        while (amp = str.byteindex("&", scan)) && amp < text_end
          semi = str.byteindex(";", amp + 1)
          break unless semi && semi < text_end

          ref = str.byteslice(amp + 1, semi - amp - 1)
          if (entry = @ext_entities[ref])
            sys_id, base_dir = entry
            ext_path = _resolve_local_system_id(sys_id, base_dir)
            replacement = if ext_path
              raw = File.read(ext_path, encoding: Encoding::UTF_8)
              raw.sub(/\A(?:\uFEFF)?<\?xml\b.*?\?>\r?\n?/m, "")
            else
              ""
            end
            new_str = String.new("", capacity: @len + replacement.bytesize, encoding: Encoding::UTF_8)
            new_str << str.byteslice(0, amp) if amp > 0
            new_str << replacement
            tail_start = semi + 1
            new_str << str.byteslice(tail_start, @len - tail_start) if tail_start < @len
            @str = new_str
            @len = new_str.bytesize
            @pos = pos
            @next_amp = 0
            @next_cr = 0
            @ext_entity_depth += 1
            return true
          end
          scan = semi + 1
        end
        false
      rescue StandardError
        false
      end

      # --- 7-bit Lossless Fixnum-Packed Name Interning (up to 8 ASCII bytes in ONE Fixnum!) ---
      def intern_slice(str, start, nlen)
        return "" if nlen <= 0

        if nlen <= 8
          key1 = 1
          i = start
          e = start + nlen
          while i < e
            b = str.getbyte(i)
            return -str.byteslice(start, nlen) if b >= 128
            key1 = (key1 << 7) | b
            i += 1
          end
          pool = @name_pool
          cached = pool[key1]
          return cached if cached

          s = -str.byteslice(start, nlen)
          pool[key1] = s
          s
        else
          intern_slice_long(str, start, nlen)
        end
      end

      def intern_slice_long(str, start, nlen)
        if nlen <= 16
          key1 = 1
          key2 = 1
          i = start
          mid = start + 8
          e = start + nlen
          while i < mid
            b = str.getbyte(i)
            return -str.byteslice(start, nlen) if b >= 128
            key1 = (key1 << 7) | b
            i += 1
          end
          while i < e
            b = str.getbyte(i)
            return -str.byteslice(start, nlen) if b >= 128
            key2 = (key2 << 7) | b
            i += 1
          end
          sub = @name_pool2[key1]
          if sub
            cached = sub[key2]
            return cached if cached
          else
            sub = {}
            @name_pool2[key1] = sub
          end
          s = -str.byteslice(start, nlen)
          sub[key2] = s
          s
        else
          -str.byteslice(start, nlen)
        end
      end

      def resolve_qname_ns
        qn = name
        colon = @name_colon
        if colon >= 0
          if colon == 0 || colon + 1 >= qn.bytesize || qn.byteindex(":", colon + 1)
            @prefix_str = nil
            @local_str  = qn
            @ns_uri_str = nil
          else
            pair = @qname_split[qn]
            if pair
              prefix = pair[0]
              local  = pair[1]
            else
              prefix = -qn.byteslice(0, colon)
              local = -qn.byteslice(colon + 1, qn.bytesize - colon - 1)
              @qname_split[qn] = [prefix, local]
            end
            uri = lookup_ns_uri(prefix)
            if uri
              @prefix_str = prefix
              @local_str  = local
              @ns_uri_str = uri
            else
              @prefix_str = nil
              @local_str  = qn
              @ns_uri_str = nil
            end
          end
        else
          @prefix_str = nil
          @local_str  = qn
          @ns_uri_str = @default_ns_uri
        end
        @ns_resolved = true
      end

      def collapse_reader_spaces(val)
        len = val.bytesize
        return val if len == 0
        s = 0
        s += 1 while s < len && val.getbyte(s) == 32
        e = len
        e -= 1 while e > s && val.getbyte(e - 1) == 32
        sub = (s == 0 && e == len) ? val : val.byteslice(s, e - s)
        return sub unless sub.byteindex("  ")
        sub.gsub(/ {2,}/, " ")
      end

      def ensure_attrs_parsed
        return @attr_parsed if @attr_parsed

        out = []
        src = @attr_src_str
        pos = @attr_start
        aend = @attr_end
        table = CHAR_CLASS
        atbl = ATTR_SPECIAL_BYTE
        non_cdata_map = @attlist_non_cdata ? @attlist_non_cdata[name] : nil
        seen_ns_keys = nil

        while pos < aend
          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= aend

          ns = pos
          colon = -1
          while pos < aend && (table[src.getbyte(pos)] & MASK_NAME_CHAR) != 0
            colon = pos - ns if colon < 0 && src.getbyte(pos) == 58
            pos += 1
          end
          nl = pos - ns
          break if nl == 0

          key = intern_slice(src, ns, nl)
          local_key = key
          is_ns = (key.getbyte(0) == 120 && key.bytesize >= 5 &&
            key.getbyte(1) == 109 && key.getbyte(2) == 108 &&
            key.getbyte(3) == 110 && key.getbyte(4) == 115 &&
            (key.bytesize == 5 || (key.bytesize > 6 && key.getbyte(5) == 58)))

          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break unless pos < aend && src.getbyte(pos) == 61
          pos += 1
          while pos < aend && (table[src.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          break if pos >= aend

          q = src.getbyte(pos)
          if q == 34 || q == 39
            pos += 1
            vs = pos
            has_special = false
            while pos < aend
              vb = src.getbyte(pos)
              break if vb == q
              has_special = true if atbl[vb]
              pos += 1
            end
            break if pos >= aend
            is_nc = non_cdata_map && non_cdata_map[key]
            val = if has_special
              normalize_attr_span_slow(src, vs, pos, is_nc)
            else
              v = src.byteslice(vs, pos - vs)
              is_nc ? collapse_reader_spaces(v) : v
            end
            if is_ns
              if key == "xmlns:xml" && val != XML_NS_URI
                pos += 1
                next
              end
              (seen_ns_keys ||= {})[key] = true
            elsif colon >= 0 && colon > 0 && colon + 1 < nl && !key.byteindex(":", colon + 1)
              uri = lookup_ns_uri(-src.byteslice(ns, colon))
              if uri && !uri.empty?
                local_key = -src.byteslice(ns + colon + 1, nl - colon - 1)
              end
            end
            out << key << val << is_ns << local_key
            pos += 1
          else
            break
          end
        end

        if @default_xmlns && (dlist = @default_xmlns[name])
          di = 0
          while di < dlist.length
            dkey = dlist[di]
            dval = dlist[di + 1]
            unless seen_ns_keys && seen_ns_keys[dkey]
              out << dkey << dval << true << dkey
            end
            di += 2
          end
        end

        @attr_parsed = out
      end

      def attributes_from_source
        h = {}
        src = @attr_src_str
        pos = @attr_start
        aend = @attr_end

        while pos < aend
          while pos < aend
            b = src.getbyte(pos)
            break unless b == 32 || b == 9 || b == 10 || b == 13
            pos += 1
          end
          break if pos >= aend

          ns = pos
          colon = -1
          while pos < aend
            b = src.getbyte(pos)
            break unless b >= 128 || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
              b == 95 || b == 58 || (b >= 48 && b <= 57) || b == 45 || b == 46
            colon = pos - ns if colon < 0 && b == 58
            pos += 1
          end
          nl = pos - ns
          break if nl == 0

          key = intern_slice(src, ns, nl)
          is_ns = key.getbyte(0) == 120 && key.bytesize >= 5 &&
            key.getbyte(1) == 109 && key.getbyte(2) == 108 &&
            key.getbyte(3) == 110 && key.getbyte(4) == 115 &&
            (key.bytesize == 5 || key.getbyte(5) == 58)

          while pos < aend
            b = src.getbyte(pos)
            break unless b == 32 || b == 9 || b == 10 || b == 13
            pos += 1
          end
          break unless pos < aend && src.getbyte(pos) == 61
          pos += 1
          while pos < aend
            b = src.getbyte(pos)
            break unless b == 32 || b == 9 || b == 10 || b == 13
            pos += 1
          end
          break if pos >= aend

          q = src.getbyte(pos)
          if q == 34 || q == 39
            pos += 1
            vs = pos
            has_special = false
            while pos < aend
              vb = src.getbyte(pos)
              break if vb == q
              has_special = true if vb == 38 || vb == 9 || vb == 10 || vb == 13
              pos += 1
            end
            break if pos >= aend
            val = has_special ? normalize_attr_span_slow(src, vs, pos) : src.byteslice(vs, pos - vs)
            if is_ns
              h[key] = val
            elsif colon >= 0
              uri = lookup_ns_uri(-src.byteslice(ns, colon))
              if uri && !uri.empty?
                h[-src.byteslice(ns + colon + 1, nl - colon - 1)] = val
              else
                h[key] = val
              end
            else
              h[key] = val
            end
            pos += 1
          else
            break
          end
        end

        h
      end

      def normalize_attr_span_slow(src, vs, qend, non_cdata = false)
        return +"" if qend <= vs

        val = src.byteslice(vs, qend - vs)
        if val.byteindex("\r") || val.byteindex("\n") || val.byteindex("\t")
          val.gsub!("\r\n", " ")
          val.tr!("\r\n\t", "   ")
        end
        if val.byteindex("&")
          if non_cdata && (@options & XML::ParseOptions::NOENT) == 0 && @entities && reader_has_custom_entity?(val)
            val = collapse_reader_spaces(val)
            return decode_entities_span_strict(val, 0, val.bytesize, 0, true)
          end
          val = decode_entities_span_strict(val, 0, val.bytesize, 0, true)
        end
        non_cdata ? collapse_reader_spaces(val) : val
      end

      def reader_has_custom_entity?(val)
        amp = val.byteindex("&")
        while amp
          semi = val.byteindex(";", amp + 1)
          if semi && semi > amp + 1 && val.getbyte(amp + 1) != 35
            ename = val.byteslice(amp + 1, semi - amp - 1)
            return true if !PREDEFINED.key?(ename) && @entities.key?(ename)
          end
          amp = val.byteindex("&", amp + 1)
        end
        false
      end

      # Single-allocation text entity & CR decoder directly over @str[@val_start, @val_len]!
      def decode_text_value_slow
        if @val_has_cr
          s = @str.byteslice(@val_start, @val_len)
          s.gsub!("\r\n", "\n")
          s.tr!("\r", "\n") if s.byteindex("\r")
          @val_has_amp ? decode_entities_span_strict(s, 0, s.bytesize, 0, false) : s
        else
          decode_entities_span_strict(@str, @val_start, @val_start + @val_len, 0, false)
        end
      end

      # Zero-kwargs, single-output-String strict entity decoder!
      def decode_entities_span_strict(str, pos, end_pos, depth, in_attr = false)
        amp = str.byteindex("&", pos)
        if !amp || amp >= end_pos
          return str.byteslice(pos, end_pos - pos)
        end

        out = +""
        entities = @entities

        while amp && amp < end_pos
          out << str.byteslice(pos, amp - pos) if amp > pos

          semi = str.byteindex(";", amp + 1)
          unless semi && semi < end_pos && semi > amp + 1
            raise_syntax_error("xmlParseEntityRef: no name")
          end

          ref_start = amp + 1
          ref_len = semi - ref_start
          raise_syntax_error("xmlParseEntityRef: no name") if ref_len <= 0

          if str.getbyte(ref_start) == 35 # '#'
            cp = XmlParser._parse_char_ref(str, ref_start + 1, semi)
            unless cp && XmlParser._valid_xml_char?(cp)
              raise_syntax_error("Invalid charRef")
            end
            out << cp.chr(Encoding::UTF_8)
          elsif ref_len == 3 && str.getbyte(ref_start) == 97 && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112
            out << "&"
          elsif ref_len == 2 && str.getbyte(ref_start + 1) == 116
            b0 = str.getbyte(ref_start)
            if b0 == 108
              out << "<"
            elsif b0 == 103
              out << ">"
            else
              decode_named_entity_strict(out, str.byteslice(ref_start, ref_len), entities, depth, in_attr)
            end
          elsif ref_len == 4
            b0 = str.getbyte(ref_start)
            if b0 == 113 && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116
              out << '"'
            elsif b0 == 97 && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115
              out << "'"
            else
              decode_named_entity_strict(out, str.byteslice(ref_start, ref_len), entities, depth, in_attr)
            end
          else
            decode_named_entity_strict(out, str.byteslice(ref_start, ref_len), entities, depth, in_attr)
          end

          pos = semi + 1
          amp = str.byteindex("&", pos)
        end

        out << str.byteslice(pos, end_pos - pos) if pos < end_pos
        out
      end

      def decode_named_entity_strict(out, ename, entities, depth, in_attr = false)
        if entities && (ev = entities[ename])
          if depth < 40
            expanded = ev.byteindex("&") ? decode_entities_span_strict(ev, 0, ev.bytesize, depth + 1, in_attr) : ev
            if in_attr && (expanded.byteindex("\r") || expanded.byteindex("\n") || expanded.byteindex("\t"))
              expanded = expanded.tr("\r\n\t", "   ")
            end
            out << expanded
          else
            raise_syntax_error("Detected an entity reference loop")
          end
        elsif @ext_entities && @ext_entities.key?(ename)
          nil
        elsif @has_unloaded_ext_dtd
          nil
        else
          raise_syntax_error("Entity '#{ename}' not defined")
        end
      end

      # --- Subtree Lookahead (for outer_xml / inner_xml / expand validation) ---
      def validate_current_element_subtree
        return if @tok_end <= @validated_until

        end_pos = find_and_validate_matching_end_tag(for_expand: true)
        @validated_until = end_pos if end_pos > @validated_until
      end

      def find_and_validate_matching_end_tag(return_inner_end: false, for_expand: false)
        pos = @tok_end
        depth = 1
        # fill_io_buffer only appends, so these byte ranges stay valid throughout the scan.
        name_starts = [@tok_start + 1]
        name_lengths = [name.bytesize]
        pos_stack = [@tok_start]

        while true
          if pos >= @len
            if !@io_eof
              fill_io_buffer(false)
              next if pos < @len
            end
            tag = @str.byteslice(name_starts.last, name_lengths.last)
            line = line_at_byte(pos_stack.last)
            raise_syntax_error("Premature end of data in tag #{tag} line #{line}")
          end

          str = @str
          len = @len
          b = str.getbyte(pos)
          if b == 60
            while !@io_eof && pos + 9 >= len
              fill_io_buffer(false)
              str = @str
              len = @len
            end
            if pos + 1 >= len
              tag = @str.byteslice(name_starts.last, name_lengths.last)
              line = line_at_byte(pos_stack.last)
              raise_syntax_error("Premature end of data in tag #{tag} line #{line}")
            end

            b1 = str.getbyte(pos + 1)
            if b1 == 47
              gt = str.byteindex(">", pos + 2)
              while !gt && !@io_eof
                fill_io_buffer(false)
                str = @str
                len = @len
                gt = str.byteindex(">", pos + 2)
              end
              unless gt
                tag = @str.byteslice(name_starts.last, name_lengths.last)
                line = line_at_byte(pos_stack.last)
                raise_syntax_error("Premature end of data in tag #{tag} line #{line}")
              end

              ns = pos + 2
              ne = ns
              while ne < gt
                b = str.getbyte(ne)
                break unless b >= 128 || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
                  b == 95 || b == 58 || (b >= 48 && b <= 57) || b == 45 || b == 46
                ne += 1
              end
              expected_start = name_starts.pop
              expected_length = name_lengths.pop
              pos_stack.pop
              matches = ne - ns == expected_length
              if matches
                i = 0
                while i < expected_length
                  if str.getbyte(expected_start + i) != str.getbyte(ns + i)
                    matches = false
                    break
                  end
                  i += 1
                end
              end
              unless matches
                expected = str.byteslice(expected_start, expected_length)
                cname = str.byteslice(ns, ne - ns)
                raise_syntax_error("Opening and ending tag mismatch: #{expected} and #{cname}")
              end
              depth -= 1
              return (return_inner_end ? pos : (gt + 1)) if depth == 0
              pos = gt + 1
            elsif b1 == 33
              if pos + 3 < len && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45
                close = str.byteindex("-->", pos + 4)
                while !close && !@io_eof
                  fill_io_buffer(false)
                  str = @str
                  len = @len
                  close = str.byteindex("-->", pos + 4)
                end
                raise_syntax_error("Comment not terminated") unless close
                pos = close + 3
              elsif pos + 8 < len && str.getbyte(pos + 2) == 91 && str.byteslice(pos + 2, 7) == "[CDATA["
                close = str.byteindex("]]>", pos + 9)
                while !close && !@io_eof
                  fill_io_buffer(false)
                  str = @str
                  len = @len
                  close = str.byteindex("]]>", pos + 9)
                end
                raise_syntax_error("Sequence ']]>' not found") unless close
                pos = close + 3
              else
                gt = str.byteindex(">", pos + 2)
                raise_syntax_error("Extra content at the end of the document") unless gt
                pos = gt + 1
              end
            elsif b1 == 63
              close = str.byteindex("?>", pos + 2)
              while !close && !@io_eof
                fill_io_buffer(false)
                str = @str
                len = @len
                close = str.byteindex("?>", pos + 2)
              end
              raise_syntax_error("ParsePI: PI never end ...") unless close
              pos = close + 2
            elsif b1 >= 128 || (b1 >= 65 && b1 <= 90) || (b1 >= 97 && b1 <= 122) || b1 == 95 || b1 == 58
              i = pos + 1
              ns = i
              while true
                while i < len
                  b = str.getbyte(i)
                  unless b >= 128 || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
                      b == 95 || b == 58 || (b >= 48 && b <= 57) || b == 45 || b == 46
                    break
                  end
                  i += 1
                end
                break if i < len || @io_eof
                fill_io_buffer(false)
                str = @str
                len = @len
              end
              name_length = i - ns
              quote = 0
              gt = nil
              while true
                while i < len
                  cb = str.getbyte(i)
                  if quote != 0
                    quote = 0 if cb == quote
                  elsif cb == 34 || cb == 39
                    quote = cb
                  elsif cb == 62
                    gt = i
                    break
                  end
                  i += 1
                end
                break if gt
                if !@io_eof
                  fill_io_buffer(false)
                  str = @str
                  len = @len
                else
                  raise_syntax_error("Extra content at the end of the document")
                end
              end
              sc = (gt > pos + 1 && str.getbyte(gt - 1) == 47)
              unless sc
                name_starts.push(ns)
                name_lengths.push(name_length)
                pos_stack.push(pos)
                depth += 1
              end
              pos = gt + 1
            else
              raise_syntax_error("StartTag: invalid element name")
            end
          else
            lt = str.byteindex("<", pos)
            if !lt && !@io_eof
              fill_io_buffer(false)
              str = @str
              len = @len
              lt = str.byteindex("<", pos)
            end
            tend = lt || len
            unless for_expand
              amp = str.byteindex("&", pos)
              if amp && amp < tend
                decode_entities_span_strict(str, pos, tend, 0)
              end
            end
            pos = tend
          end
        end
      end

      # --- Scopes (Namespaces, xml:lang, xml:base) ---
      def lookup_ns_uri(prefix)
        return XML_NS_URI if prefix == "xml"

        prefixes = @ns_prefixes
        i = prefixes.length - 1
        while i >= 0
          return @ns_uris[i] if prefixes[i] == prefix
          i -= 1
        end
        nil
      end

      def pop_scopes(depth)
        nd = @ns_depths
        n = nd.length
        if n > 0 && nd[n - 1] == depth
          np = @ns_prefixes
          nu = @ns_uris
          refreshed_default = false
          while n > 0 && nd[n - 1] == depth
            nd.pop
            pref = np.pop
            nu.pop
            refreshed_default = true if pref.nil?
            n -= 1
          end
          if refreshed_default
            @default_ns_uri = nil
            i = np.length - 1
            while i >= 0
              if np[i].nil?
                u = nu[i]
                @default_ns_uri = u.empty? ? nil : u
                break
              end
              i -= 1
            end
          end
        end

        ld = @lang_depths
        ln = ld.length
        if ln > 0 && ld[ln - 1] == depth
          lv = @lang_vals
          while ln > 0 && ld[ln - 1] == depth
            ld.pop
            lv.pop
            ln -= 1
          end
          @cur_lang = ln > 0 ? lv[ln - 1] : nil
        end

        bd = @base_depths
        bn = bd.length
        if bn > 0 && bd[bn - 1] == depth
          bv = @base_vals
          while bn > 0 && bd[bn - 1] == depth
            bd.pop
            bv.pop
            bn -= 1
          end
          @cur_base = bn > 0 ? bv[bn - 1] : nil
        end

        top = 0
        top = nd[n - 1] if n > 0 && nd[n - 1] > top
        top = ld[ln - 1] if ln > 0 && ld[ln - 1] > top
        top = bd[bn - 1] if bn > 0 && bd[bn - 1] > top
        @scope_top_depth = top
      end

      def resolve_base_uri(parent_base, rel)
        return rel if parent_base.nil? || parent_base.empty?
        return parent_base if rel.nil? || rel.empty?

        URI.join(parent_base, rel).to_s
      rescue URI::InvalidURIError
        rel
      end

      def raise_syntax_error(message, code: nil, domain: nil)
        @state = 5
        @has_fatal_error = true
        err = XML::SyntaxError.new(message, domain: domain, code: code, line: current_line, column: current_column, level: 3)
        errs = self.errors
        unless errs.is_a?(Array)
          raise TypeError, "wrong argument type #{errs.class} (expected Array)"
        end
        errs << err
        raise err
      end
    end
  end
end

Nokogiri::XML::Reader.include(Nokogiri::Pure::XmlReader)

Nokogiri::XML::Reader.class_eval do
  remove_method :attributes

  def attributes
    t = @node_type
    return {} unless t == 1 || t == 15

    validate_current_element_subtree if t == 1 && !@self_closing
    return {} unless @attr_has_any

    attributes_from_source
  end
end
