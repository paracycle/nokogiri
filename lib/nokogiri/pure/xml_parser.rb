# frozen_string_literal: true

module Nokogiri
  module Pure
    # High-speed, ZJIT-optimized pure-Ruby XML 1.0 scanner and DOM tree builder.
    # Uses direct byte scanning (`getbyte`, `bytesize`, 2-arg `byteslice`, SIMD `byteindex`),
    # a 256-entry frozen Fixnum character-class table, lossless Fixnum-packed name interning,
    # zero-allocation closing tag verification, and flat namespace stacks.
    class XmlParser
      # Character class bitmasks for 256-byte lookup table
      MASK_WS         = 1  # \t \n \r space
      MASK_NAME_START = 2  # A-Z a-z _ : non-ASCII (>= 0x80)
      MASK_NAME_CHAR  = 4  # NAME_START + 0-9 - .
      MASK_DIGIT      = 8  # 0-9
      MASK_HEX        = 16 # 0-9 A-F a-f

      CHAR_CLASS = begin
        tbl = Array.new(256, 0)
        tbl[9]  |= MASK_WS # \t
        tbl[10] |= MASK_WS # \n
        tbl[13] |= MASK_WS # \r
        tbl[32] |= MASK_WS # ' '

        (65..90).each  { |b| tbl[b] |= MASK_NAME_START | MASK_NAME_CHAR } # A-Z
        (97..122).each { |b| tbl[b] |= MASK_NAME_START | MASK_NAME_CHAR } # a-z
        tbl[95] |= MASK_NAME_START | MASK_NAME_CHAR # _
        tbl[58] |= MASK_NAME_START | MASK_NAME_CHAR # :
        (128..255).each { |b| tbl[b] |= MASK_NAME_START | MASK_NAME_CHAR } # UTF-8 multibyte

        (48..57).each { |b| tbl[b] |= MASK_NAME_CHAR | MASK_DIGIT | MASK_HEX } # 0-9
        tbl[45] |= MASK_NAME_CHAR # -
        tbl[46] |= MASK_NAME_CHAR # .

        (65..70).each  { |b| tbl[b] |= MASK_HEX } # A-F
        (97..102).each { |b| tbl[b] |= MASK_HEX } # a-f
        tbl.freeze
      end

      PREDEFINED_ENTITIES = {
        "amp"  => "&",
        "lt"   => "<",
        "gt"   => ">",
        "quot" => '"',
        "apos" => "'",
      }.freeze

      # Frozen pre-interned indentation strings ("\n", "\n ", "\n  ", ..., "\n" + " " * 32)
      # and tab indentations ("\n\t", ..., "\n" + "\t" * 16).
      # Eliminates tens of thousands of String allocations on deeply formatted XML documents!
      INDENT_STRINGS = Array.new(33) { |n| -("\n" + " " * n) }.freeze
      TAB_INDENT_STRINGS = Array.new(17) { |n| -("\n" + "\t" * n) }.freeze

      # Frozen ASCII single-character strings for zero-alloc 1-byte text/attr values ("1".."5", etc.)
      ASCII_CHARS = Array.new(128) { |i| -i.chr(Encoding::UTF_8) }.freeze

      # Per-Thread/Ractor bounded direct-mapped Fixnum-packed name & value interning caches.
      # Fetched ONCE per XmlParser#initialize (~8 ns/doc, 0 overhead in hot loops, 100% Thread- & Ractor-safe).
      class Cache
        attr_reader :name1_k, :name1_v, :name1_hash,
                    :name2_k1, :name2_k2, :name2_v, :name2_hash,
                    :qname_keys, :qname_prefs, :qname_locals, :qname_hash,
                    :val7_k, :val7_s

        def initialize
          @name1_k      = Array.new(1024, 0)
          @name1_v      = Array.new(1024)
          @name1_hash   = {}

          @name2_k1     = Array.new(1024, 0)
          @name2_k2     = Array.new(1024, 0)
          @name2_v      = Array.new(1024)
          @name2_hash   = {}

          @qname_keys   = Array.new(128)
          @qname_prefs  = Array.new(128)
          @qname_locals = Array.new(128)
          @qname_hash   = {}

          @val7_k       = Array.new(1024, 0)
          @val7_s       = Array.new(1024)
        end
      end

      # 256-entry table for single-pass text special-byte scan (\n, \r, &)
      TEXT_SPECIAL_BYTE = begin
        tbl = Array.new(256, false)
        tbl[10] = true # \n
        tbl[13] = true # \r
        tbl[38] = true # &
        tbl.freeze
      end

      # 256-entry table for single-pass attribute normalization scan (&, \n, \r, \t)
      ATTR_SPECIAL_BYTE = begin
        tbl = Array.new(256, false)
        tbl[9]  = true # \t
        tbl[10] = true # \n
        tbl[13] = true # \r
        tbl[38] = true # &
        tbl.freeze
      end

      MAX_ENTITY_EXPANSION_DEPTH = 40
      MAX_ENTITY_EXPANSION_BYTES = 10_000_000

      OPT_RECOVER  = XML::ParseOptions::RECOVER
      OPT_NOENT    = XML::ParseOptions::NOENT
      OPT_DTDLOAD  = XML::ParseOptions::DTDLOAD
      OPT_DTDVALID = XML::ParseOptions::DTDVALID
      OPT_NOERROR  = XML::ParseOptions::NOERROR
      OPT_NOBLANKS = XML::ParseOptions::NOBLANKS
      OPT_NOCDATA  = XML::ParseOptions::NOCDATA
      OPT_NONET     = XML::ParseOptions::NONET
      OPT_NSCLEAN   = XML::ParseOptions::NSCLEAN
      OPT_HUGE      = XML::ParseOptions::HUGE
      OPT_BIG_LINES = XML::ParseOptions::BIG_LINES

      class << self
        def parse(input, url, encoding, options_int, doc_class = XML::Document)
          if doc_class.equal?(XML::Document)
            doc = XML::Document.allocate
            doc._init_document("1.0")
            doc._url = url if url
          else
            doc = doc_class.allocate
            doc._init_document("1.0")
            doc._url = url if url
            doc.send(:initialize)
          end

          parser = new(doc, input, url, encoding, options_int)
          parser.parse_document
          doc._decorate_children if doc._has_decorators?
          doc
        end

        def parse_in_context(context_node, contents, options_int)
          doc = context_node.document
          wrapper = XML::Element._fast_new(doc, "__context__", 0)

          parser = new(doc, contents, doc.url, doc.encoding, options_int)
          parser.parse_fragment_into(wrapper, context_node)

          arr = []
          has_dec = doc._has_decorators?
          c = wrapper._first_child
          while c
            nxt = c._next_sibling
            c._parent = nil
            c._prev_sibling = nil
            c._next_sibling = nil
            c.traverse { |n| doc.decorate(n) } if has_dec
            arr << c
            c = nxt
          end
          wrapper._first_child = nil
          wrapper._last_child = nil
          XML::NodeSet._from_array(doc, arr)
        end

        def decode_entities(str, doc = nil)
          return str unless str.byteindex("&")

          _decode_entities_into(str, doc, false, nil)
        end

        def _decode_entities_into(str, doc, expand_custom, error_cb, depth = 0)
          len = str.bytesize
          amp = str.byteindex("&")
          return str unless amp

          out = String.new(capacity: len, encoding: str.encoding)
          pos = 0
          entities = doc ? doc._entities : nil

          while amp
            out << str.byteslice(pos, amp - pos) if amp > pos
            semi = str.byteindex(";", amp + 1)
            if semi && semi - amp <= 64
              ref_start = amp + 1
              ref_len = semi - ref_start
              if ref_len > 0 && str.getbyte(ref_start) == 35 # '#'
                cp = _parse_char_ref(str, ref_start + 1, semi)
                if cp && _valid_xml_char?(cp)
                  out << cp
                  pos = semi + 1
                  amp = str.byteindex("&", pos)
                  next
                else
                  error_cb&.call("Invalid charRef")
                end
              elsif ref_len > 0
                name = str.byteslice(ref_start, ref_len)
                if (pre = PREDEFINED_ENTITIES[name])
                  out << pre
                  pos = semi + 1
                  amp = str.byteindex("&", pos)
                  next
                elsif entities && (decl = entities[name])
                  val = decl.content
                  if val
                    if depth < MAX_ENTITY_EXPANSION_DEPTH && out.bytesize < MAX_ENTITY_EXPANSION_BYTES
                      if val.byteindex("&")
                        out << _decode_entities_into(val, doc, expand_custom, error_cb, depth + 1)
                      else
                        out << val
                      end
                    else
                      error_cb&.call("Detected an entity reference loop")
                    end
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                else
                  error_cb&.call("Entity '#{name}' not defined")
                end
              else
                error_cb&.call("xmlParseEntityRef: no name")
              end
            else
              error_cb&.call("xmlParseEntityRef: no name")
            end

            out << "&"
            pos = amp + 1
            amp = str.byteindex("&", pos)
          end

          out << str.byteslice(pos, len - pos) if pos < len
          out
        end

        def _parse_char_ref(str, start_pos, end_pos)
          return nil if start_pos >= end_pos

          b0 = str.getbyte(start_pos)
          val = 0
          if b0 == 120 # 'x' (hex)
            i = start_pos + 1
            return nil if i >= end_pos
            while i < end_pos
              b = str.getbyte(i)
              if b >= 48 && b <= 57
                val = (val << 4) | (b - 48)
              elsif b >= 65 && b <= 70
                val = (val << 4) | (b - 55)
              elsif b >= 97 && b <= 102
                val = (val << 4) | (b - 87)
              else
                return nil
              end
              return nil if val > 0x10FFFF
              i += 1
            end
            val
          else
            i = start_pos
            while i < end_pos
              b = str.getbyte(i)
              return nil unless b >= 48 && b <= 57
              val = val * 10 + (b - 48)
              return nil if val > 0x10FFFF
              i += 1
            end
            val
          end
        end

        def _valid_xml_char?(cp)
          cp == 0x9 || cp == 0xA || cp == 0xD ||
            (cp >= 0x20 && cp <= 0xD7FF) ||
            (cp >= 0xE000 && cp <= 0xFFFD) ||
            (cp >= 0x10000 && cp <= 0x10FFFF)
        end
      end

      # Shape-stable parser state: every ivar initialized once in fixed order.
      # Uses Fixnum sentinels (@ns_top_depth = -1, @can_merge_text = 0, @last_colon = -1)
      # and 1-indexed @elem_stack (@elem_stack[0] = doc) for 0 ZJIT side exits.
      def initialize(doc, raw_input, url, explicit_encoding, options_int)
        @doc               = doc
        @raw_input         = raw_input
        @url               = url
        @explicit_encoding = explicit_encoding
        @options           = options_int
        @recover           = (options_int & OPT_RECOVER) != 0
        @noent             = (options_int & OPT_NOENT) != 0
        @noblanks          = (options_int & OPT_NOBLANKS) != 0
        @nocdata           = (options_int & OPT_NOCDATA) != 0
        @nsclean           = (options_int & OPT_NSCLEAN) != 0
        @huge              = (options_int & OPT_HUGE) != 0
        @big_lines         = (options_int & OPT_BIG_LINES) != 0
        @has_unloaded_ext_dtd = false
        @last_raw_attr_val = nil

        @str               = ""
        @len               = 0
        @pos               = 0
        @line              = 1
        @line_start        = 0
        @is_ascii          = 0

        # SIMD byteindex watermarks (eliminates byte-by-byte text & attr scanning!)
        @next_nl           = 0
        @next_amp          = 0
        @next_cr           = 0
        @next_tab          = 0

        # 1-indexed open element stack: @elem_stack[0] = @doc (0 branch & 0 exits on </root>!)
        @elem_stack        = [doc]
        @qname_stack       = [nil]
        @depth             = 0

        # Scoped namespace stack with Fixnum @ns_top_depth sentinel + 1-slot lookup cache
        @ns_prefixes       = []
        @ns_objects        = []
        @ns_depths         = []
        @ns_top_depth      = -1
        @default_ns        = nil
        @last_ns_prefix    = nil
        @last_ns_obj       = nil

        @last_colon        = -1
        @can_merge_text    = 0
        @has_root          = false
        @ext_entity_bases  = nil

        cache = Thread.current[:nokogiri_xml_parser_cache] || (Thread.current[:nokogiri_xml_parser_cache] = Cache.new)
        @cache             = cache
        @name1_k           = cache.name1_k
        @name1_v           = cache.name1_v
        @name2_k1          = cache.name2_k1
        @name2_k2          = cache.name2_k2
        @name2_v           = cache.name2_v
        @qname_keys        = cache.qname_keys
        @qname_prefs       = cache.qname_prefs
        @qname_locals      = cache.qname_locals
        @val7_k            = cache.val7_k
        @val7_s            = cache.val7_s
        @dtd_base_dir      = nil
      end

      def parse_document
        prepare_input(@raw_input, @explicit_encoding)
        return @doc if @len == 0

        @is_ascii = @str.ascii_only? ? 1 : 0
        unless @recover
          if (m = @str.match(/[\x00-\x08\x0B\x0C\x0E-\x1F]/))
            record_error("PCDATA invalid Char value #{m[0].getbyte(0)}")
          end
        end
        @doc._source_bytesize = @len
        parse_loop(@doc, false)

        # Check for unclosed elements at EOF
        if @depth > 0
          unclosed = @qname_stack[@depth]
          record_error("Premature end of data in tag #{unclosed} line #{@line}")
        elsif !@has_root && !@doc._first_child
          record_error("Document is empty")
        end

        @doc
      end

      def parse_fragment_into(wrapper, context_node)
        prepare_input(@raw_input, @explicit_encoding)
        return if @len == 0

        @is_ascii = @str.ascii_only? ? 1 : 0

        # Seed namespace stack from context_node
        if context_node && context_node._node_type == XML::Node::ELEMENT_NODE
          scopes = context_node.namespace_scopes
          i = scopes.length - 1
          while i >= 0
            ns = scopes[i]
            @ns_prefixes << ns.prefix
            @ns_objects  << ns
            @ns_depths   << 0
            @ns_top_depth = 0
            @default_ns = ns if ns.prefix.nil?
            i -= 1
          end
        end

        @elem_stack[1]  = wrapper
        @qname_stack[1] = "__context__"
        @depth = 1
        @has_root = true

        parse_loop(wrapper, true)

        if @depth > 1
          unclosed = @qname_stack[@depth]
          record_error("Premature end of data in tag #{unclosed} line #{@line}")
        end
      end

      private

      def advance_line_to(target_pos)
        str = @str
        len = @len
        nl = @next_nl
        while nl < target_pos
          @line += 1
          @line_start = nl + 1
          nl = str.byteindex("\n", nl + 1) || len
        end
        @next_nl = nl
      end

      def prepare_input(input, explicit_enc)
        return if input.nil? || input.bytesize == 0

        in_len = input.bytesize
        b0 = input.getbyte(0)

        # Super-fast zero-copy path for standard UTF-8/ASCII strings without BOM and without explicit encoding
        if b0 != 0xEF && b0 != 0xFF && b0 != 0xFE && b0 != 0 && explicit_enc.nil?
          if !(b0 == 0x3C && in_len > 1 && input.getbyte(1) == 0) # not UTF-16LE without BOM
            enc = input.encoding
            if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
              decl_enc = (b0 == 60 && in_len > 10 && input.getbyte(1) == 63) ? sniff_xml_decl_encoding(input, 0) : nil
              if decl_enc.nil? || decl_enc.equal?("UTF-8") || (decl_enc.ascii_only? && (decl_enc.casecmp?("UTF-8") || decl_enc.casecmp?("UTF8")))
                @str = input
                @len = in_len
                @pos = 0
                @doc._encoding = decl_enc if decl_enc
                unless @str.valid_encoding?
                  record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
                  @str = @str.scrub
                  @len = @str.bytesize
                end
                return
              elsif !decl_enc.ascii_only?
                record_error("Invalid encoding name", level: 3, code: 81, domain: 8)
                @str = input.valid_encoding? ? input : input.scrub
                @len = @str.bytesize
                @pos = 0
                return
              else
                @doc._encoding = decl_enc
                target = Nokogiri::EncodingHandler.resolve_encoding(decl_enc) || Encoding::UTF_8
                @str = transcode_to_utf8(input, target)
                @len = @str.bytesize
                @pos = 0
                return
              end
            elsif enc == Encoding::ASCII_8BIT
              decl_enc = (b0 == 60 && in_len > 10 && input.getbyte(1) == 63) ? sniff_xml_decl_encoding(input, 0) : nil
              if decl_enc.nil? || decl_enc.equal?("UTF-8") || (decl_enc.ascii_only? && (decl_enc.casecmp?("UTF-8") || decl_enc.casecmp?("UTF8")))
                s = input.dup.force_encoding(Encoding::UTF_8)
                @doc._encoding = decl_enc if decl_enc
                unless s.valid_encoding?
                  record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
                  s = s.scrub
                end
                @str = s
                @len = s.bytesize
                @pos = 0
                return
              elsif !decl_enc.ascii_only?
                record_error("Invalid encoding name", level: 3, code: 81, domain: 8)
                s = input.dup.force_encoding(Encoding::UTF_8)
                s = s.scrub unless s.valid_encoding?
                @str = s
                @len = s.bytesize
                @pos = 0
                return
              else
                @doc._encoding = decl_enc
                target = Nokogiri::EncodingHandler.resolve_encoding(decl_enc) || Encoding::UTF_8
                @str = transcode_to_utf8(input, target)
                @len = @str.bytesize
                @pos = 0
                return
              end
            end
          end
        end

        prepare_input_slow(input, explicit_enc, b0, in_len)
      end

      def prepare_input_slow(input, explicit_enc, b0, in_len)
        b1 = in_len > 1 ? input.getbyte(1) : -1
        b2 = in_len > 2 ? input.getbyte(2) : -1

        detected_bom_enc = nil
        bom_skip = 0
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          detected_bom_enc = Encoding::UTF_8
          bom_skip = 3
        elsif b0 == 0xFF && b1 == 0xFE
          if in_len >= 4 && input.getbyte(2) == 0 && input.getbyte(3) == 0
            detected_bom_enc = Encoding::UTF_32LE
            bom_skip = 4
          else
            detected_bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && b1 == 0xFF
          detected_bom_enc = Encoding::UTF_16BE
          bom_skip = 2
        elsif b0 == 0 && b1 == 0 && in_len >= 4 && input.getbyte(2) == 0xFE && input.getbyte(3) == 0xFF
          detected_bom_enc = Encoding::UTF_32BE
          bom_skip = 4
        elsif b0 == 0x3C && b1 == 0x00
          detected_bom_enc = Encoding::UTF_16LE
        elsif b0 == 0x00 && b1 == 0x3C
          detected_bom_enc = Encoding::UTF_16BE
        end

        work = bom_skip > 0 ? input.byteslice(bom_skip, in_len - bom_skip) : input
        source_enc = nil

        if explicit_enc
          @doc._encoding = explicit_enc.to_s
          source_enc = Nokogiri::EncodingHandler.resolve_encoding(explicit_enc)
        end

        if detected_bom_enc
          source_enc ||= detected_bom_enc
        end

        if source_enc.nil?
          if work.encoding != Encoding::ASCII_8BIT && work.encoding != Encoding::UTF_8 && work.encoding != Encoding::US_ASCII
            source_enc = work.encoding
            utf8_tmp = transcode_to_utf8(work, source_enc)
            decl_enc = sniff_xml_decl_encoding(utf8_tmp, 0)
            @doc._encoding = decl_enc if decl_enc
            @str = utf8_tmp
            @len = @str.bytesize
            @pos = 0
            return
          end
        end

        if source_enc && source_enc != Encoding::UTF_8
          utf8_str = transcode_to_utf8(work, source_enc)
          decl_enc = sniff_xml_decl_encoding(utf8_str, 0)
          @doc._encoding = decl_enc if decl_enc && @doc._encoding.nil?
          @doc._encoding ||= detected_bom_enc.name if detected_bom_enc
          @str = utf8_str
          @len = @str.bytesize
          @pos = 0
        else
          s = work.encoding == Encoding::UTF_8 ? work : work.dup.force_encoding(Encoding::UTF_8)
          decl_enc = sniff_xml_decl_encoding(s, 0)
          if decl_enc && !decl_enc.equal?("UTF-8") && !decl_enc.casecmp?("UTF-8") && !decl_enc.casecmp?("UTF8")
            @doc._encoding ||= decl_enc
            resolved = Nokogiri::EncodingHandler.resolve_encoding(decl_enc)
            s = transcode_to_utf8(work, resolved) if resolved
          else
            @doc._encoding ||= decl_enc if decl_enc
          end
          unless s.valid_encoding?
            record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
            s = s.scrub
          end
          @str = s
          @len = s.bytesize
          @pos = 0
        end
      end

      def transcode_to_utf8(bytes, source_enc)
        s = if bytes.encoding == source_enc
          bytes
        else
          bytes.dup.force_encoding(source_enc)
        end
        if source_enc == Encoding::UTF_8
          unless s.valid_encoding?
            record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
            s = s.scrub
          end
          return s
        end
        s.encode(Encoding::UTF_8)
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
        record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue Encoding::ConverterNotFoundError => e
        record_error("Encoding conversion error: #{e.message}", level: 3, code: 32, domain: 1)
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      # Zero-allocation XML declaration encoding sniffer (no throwaway byteslice!)
      def sniff_xml_decl_encoding(str, offset)
        return nil unless str.bytesize > offset + 10
        return nil unless str.getbyte(offset) == 60 && str.getbyte(offset + 1) == 63 && # '<?'
                          str.getbyte(offset + 2) == 120 && str.getbyte(offset + 3) == 109 && # 'xm'
                          str.getbyte(offset + 4) == 108 # 'l'
        b5 = str.getbyte(offset + 5)
        return nil unless b5 == 32 || b5 == 9 || b5 == 10 || b5 == 13

        close = str.byteindex("?>", offset + 6)
        return nil unless close

        idx = str.byteindex("encoding", offset + 6)
        return nil unless idx && idx < close

        p = idx + 8
        while p < close
          b = str.getbyte(p)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          p += 1
        end
        return nil unless p < close && str.getbyte(p) == 61 # '='
        p += 1
        while p < close
          b = str.getbyte(p)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          p += 1
        end
        return nil unless p < close
        q = str.getbyte(p)
        return nil unless q == 34 || q == 39
        p += 1
        qend = str.byteindex(q == 34 ? '"' : "'", p)
        return nil unless qend && qend < close

        elen = qend - p
        # Zero-alloc fast path for "UTF-8" / "utf-8"
        if elen == 5 && str.getbyte(p + 3) == 45 && str.getbyte(p + 4) == 56
          c0 = str.getbyte(p); c1 = str.getbyte(p + 1); c2 = str.getbyte(p + 2)
          return "UTF-8" if c0 == 85 && c1 == 84 && c2 == 70
          return "utf-8" if c0 == 117 && c1 == 116 && c2 == 102
        end
        str.byteslice(p, elen)
      end

      # Main ZJIT-optimized scanning loop with SIMD @next_nl / @next_amp / @next_cr / @next_tab watermarks.
      # Chunked into bounded parse_chunk calls so ZJIT compiles the hot loop even on the very first
      # multi-MB document without waiting for 30 separate Nokogiri::XML() calls (ZJIT has no OSR).
      def parse_loop(root_parent, is_fragment)
        str    = @str
        len    = str.bytesize
        parent = root_parent

        @next_nl  = str.byteindex("\n") || len
        @next_amp = str.byteindex("&")  || len
        @next_cr  = str.byteindex("\r") || len
        @next_tab = str.byteindex("\t") || len

        while @pos < len
          parent = parse_chunk(parent, is_fragment, str, len)
        end
      end

      def parse_chunk(parent, is_fragment, str, len)
        indents = INDENT_STRINGS
        budget = 256

        while @pos < len && budget > 0
          budget -= 1
          pos = @pos
          b = str.getbyte(pos)

          if b == 60 # '<'
            if pos + 1 >= len
              record_error("Couldn't find end of Start Tag")
              @pos = len
              break
            end

            b1 = str.getbyte(pos + 1)
            if b1 == 47 # '</' End tag
              @pos = pos + 2
              @can_merge_text = 0
              parent = parse_end_tag(parent, is_fragment)
            elsif (b1 >= 97 && b1 <= 122) || (b1 >= 65 && b1 <= 90) || b1 == 95 || b1 == 58 || b1 >= 128
              @pos = pos + 1
              @can_merge_text = 0
              parent = parse_start_tag(parent, is_fragment)
            elsif b1 == 33 # '<!' Comment, CDATA, or DOCTYPE
              parse_bang(parent, pos)
            elsif b1 == 63 # '<?' XML decl or PI
              @pos = pos + 2
              @can_merge_text = 0
              parse_pi_or_xml_decl(parent, is_fragment)
            else
              record_error("StartTag: invalid element name")
              @pos = pos + 1
            end
          else
            # Ultra-fast single-pass indentation path (`\n` + 0..32 spaces or 1..16 tabs + `<`):
            # Eliminates str.byteindex("<") C calls, double-scanning, AND advance_line_to calls on the next tag!
            if b == 10 && @depth > 0
              j = pos + 1
              if j < len && str.getbyte(j) == 9 # '\t'
                lim = pos + 17
                lim = len if lim > len
                while j < lim && str.getbyte(j) == 9
                  j += 1
                end
                if j < len && str.getbyte(j) == 60 # '<'
                  @pos = j
                  advance_line_to(pos) if @next_nl < pos
                  start_line = @line
                  if @next_nl == pos
                    @line += 1
                    @line_start = pos + 1
                    @next_nl = str.byteindex("\n", pos + 1) || len
                  end
                  unless @noblanks
                    if @can_merge_text != 0
                      append_text_node(parent, TAB_INDENT_STRINGS[j - pos - 1], start_line)
                    else
                      parent._link_xml_text_child(@doc, TAB_INDENT_STRINGS[j - pos - 1], start_line)
                    end
                  end
                  next
                end
              else
                lim = pos + 33
                lim = len if lim > len
                while j < lim && str.getbyte(j) == 32 # ' '
                  j += 1
                end
                if j < len && str.getbyte(j) == 60 # '<'
                  @pos = j
                  advance_line_to(pos) if @next_nl < pos
                  start_line = @line
                  if @next_nl == pos
                    @line += 1
                    @line_start = pos + 1
                    @next_nl = str.byteindex("\n", pos + 1) || len
                  end
                  unless @noblanks
                    if @can_merge_text != 0
                      append_text_node(parent, indents[j - pos - 1], start_line)
                    else
                      parent._link_xml_text_child(@doc, indents[j - pos - 1], start_line)
                    end
                  end
                  next
                end
              end
            elsif pos + 1 < len && str.getbyte(pos + 1) == 60 && @depth > 0 && b < 128 && b != 38 && b != 13 # 1-byte ASCII text before '<' (e.g. <quantity>2</quantity>)
              @pos = pos + 1
              unless @noblanks && (b == 32 || b == 9 || b == 10)
                advance_line_to(pos) if @next_nl < pos
                if @can_merge_text != 0
                  append_text_node(parent, ASCII_CHARS[b], @line)
                else
                  parent._link_xml_text_child(@doc, ASCII_CHARS[b], @line)
                end
              end
              next
            end

            # General text span: leap directly to next '<' via SIMD memchr (`byteindex`)!
            lt = str.byteindex("<", pos)
            text_end = lt || len
            text_len = text_end - pos
            advance_line_to(pos) if @next_nl < pos
            start_line = @line

            if @depth == 0
              parse_outside_root_text(pos, text_end)
            else
              emit_non_indent_text(parent, pos, text_end, text_len, start_line)
            end
          end
        end
        parent
      end

      def parse_bang(parent, pos)
        str = @str
        len = @len
        @can_merge_text = 0
        if pos + 3 < len && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45 # '<!--'
          @pos = pos + 4
          parse_comment(parent)
        elsif pos + 8 < len && str.getbyte(pos + 2) == 91 && # '[CDATA['
              str.getbyte(pos + 3) == 67 && str.getbyte(pos + 4) == 68 &&
              str.getbyte(pos + 5) == 65 && str.getbyte(pos + 6) == 84 &&
              str.getbyte(pos + 7) == 65 && str.getbyte(pos + 8) == 91
          @pos = pos + 9
          parse_cdata(parent)
        elsif parent.equal?(@doc) && pos + 8 < len && str.getbyte(pos + 2) == 68 && # 'DOCTYPE'
              str.getbyte(pos + 3) == 79 && str.getbyte(pos + 4) == 67 &&
              str.getbyte(pos + 5) == 84 && str.getbyte(pos + 6) == 89 &&
              str.getbyte(pos + 7) == 80 && str.getbyte(pos + 8) == 69
          @pos = pos + 9
          parse_doctype(parent)
        else
          record_error("StartTag: invalid element name")
          @pos = pos + 1
        end
      end

      def parse_outside_root_text(pos, text_end)
        str = @str
        i = pos
        while i < text_end
          cb = str.getbyte(i)
          unless cb == 32 || cb == 10 || cb == 13 || cb == 9
            advance_line_to(i) if @next_nl < i
            @pos = i
            if @has_root
              record_error("Extra content at the end of the document")
            else
              record_error("Start tag expected, '<' not found")
            end
            break
          end
          i += 1
        end
        @pos = text_end
      end

      def emit_non_indent_text(parent, pos, text_end, text_len, start_line)
        str = @str
        len = @len

        if @noblanks
          i = pos
          all_ws = true
          while i < text_end
            cb = str.getbyte(i)
            unless cb == 32 || cb == 10 || cb == 13 || cb == 9
              all_ws = false
              break
            end
            i += 1
          end
          if all_ws
            @pos = text_end
            return
          end
        end

        @next_amp = str.byteindex("&", pos) || len if @next_amp < pos
        @next_cr  = str.byteindex("\r", pos) || len if @next_cr < pos
        @pos = text_end

        if @next_cr < text_end
          emit_text_with_cr(parent, pos, text_len, @next_amp < text_end, start_line)
        elsif @next_amp < text_end
          emit_text_with_entities_slice(parent, pos, text_end, @next_amp, start_line)
        else
          raw = if text_len == 1
            b0 = str.getbyte(pos)
            b0 < 128 ? ASCII_CHARS[b0] : str.byteslice(pos, 1)
          else
            str.byteslice(pos, text_len)
          end
          if @can_merge_text != 0
            append_text_node(parent, raw, start_line)
          else
            parent._link_xml_text_child(@doc, raw, start_line)
          end
        end
      end

      def emit_text_with_cr(parent, pos, text_len, has_amp, start_line)
        raw = @str.byteslice(pos, text_len)
        raw = raw.gsub("\r\n", "\n")
        raw.tr!("\r", "\n") if raw.byteindex("\r")
        if has_amp
          emit_text_with_entities(parent, raw, start_line)
        else
          append_text_node(parent, raw, start_line)
        end
      end

      def append_text_node(parent, text, line)
        last = parent._last_child
        if last && last._node_type == XML::Node::TEXT_NODE
          last._content = last._content + text
        elsif @depth > 0
          parent._link_xml_text_child(@doc, text, line)
        else
          parent._append_child_fast(XML::Text._fast_new(@doc, text, line))
        end
      end

      # Ultra-fast in-place shrink `bytesplice` entity decoder (1 alloc total, 0 throwaway slices, ~2-3 C calls/text!):
      # Slices @str[start_pos...text_end] once (already UTF-8) and shrinks predefined entities (&amp;, &lt;, &gt;, &quot;, &apos;) in place.
      # Falls back to streaming decoder on numeric char refs, custom/external entities, malformed '&', or spans > 2048 bytes.
      def emit_text_with_entities_slice(parent, start_pos, text_end, first_amp, line)
        str = @str
        len = str.bytesize
        span_len = text_end - start_pos
        if span_len > 2048
          emit_text_with_entities_slice_slow(parent, +"", start_pos, first_amp, text_end, line)
          return
        end

        out = str.byteslice(start_pos, span_len)
        is_ascii = @is_ascii
        out.force_encoding(Encoding::ASCII_8BIT) if is_ascii == 0
        shrink = 0
        amp = first_amp
        pos = start_pos

        while amp && amp < text_end
          ref_start = amp + 1
          if ref_start + 2 < text_end
            b0 = str.getbyte(ref_start)
            if b0 == 97 # 'a': &amp; or &apos;
              if ref_start + 3 < text_end && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112 && str.getbyte(ref_start + 3) == 59
                out.bytesplice(amp - start_pos - shrink, 5, "&")
                shrink += 4
                pos = ref_start + 4
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              elsif ref_start + 4 < text_end && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115 && str.getbyte(ref_start + 4) == 59
                out.bytesplice(amp - start_pos - shrink, 6, "'")
                shrink += 5
                pos = ref_start + 5
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 108 # 'l': &lt;
              if str.getbyte(ref_start + 1) == 116 && str.getbyte(ref_start + 2) == 59
                out.bytesplice(amp - start_pos - shrink, 4, "<")
                shrink += 3
                pos = ref_start + 3
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 103 # 'g': &gt;
              if str.getbyte(ref_start + 1) == 116 && str.getbyte(ref_start + 2) == 59
                out.bytesplice(amp - start_pos - shrink, 4, ">")
                shrink += 3
                pos = ref_start + 3
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 113 # 'q': &quot;
              if ref_start + 4 < text_end && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116 && str.getbyte(ref_start + 4) == 59
                out.bytesplice(amp - start_pos - shrink, 6, '"')
                shrink += 5
                pos = ref_start + 5
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            end
          end

          # Cold path: numeric char refs, custom/external entities, or malformed '&'
          out.force_encoding(Encoding::UTF_8) if is_ascii == 0
          prefix = out.byteslice(0, amp - start_pos - shrink)
          emit_text_with_entities_slice_slow(parent, prefix, amp, amp, text_end, line)
          return
        end

        out.force_encoding(Encoding::UTF_8) if is_ascii == 0
        @next_amp = amp || (pos < text_end ? len : (@next_amp < text_end ? (str.byteindex("&", text_end) || len) : @next_amp))
        unless out.empty?
          if @can_merge_text != 0
            append_text_node(parent, out, line)
          else
            parent._link_xml_text_child(@doc, out, line)
          end
        end
      end

      def emit_text_with_entities_slice_slow(parent, buf, start_pos, first_amp, text_end, line)
        str      = @str
        len      = @len
        entities = @doc._entities
        pos      = start_pos
        amp      = first_amp

        while amp && amp < text_end
          buf << str.byteslice(pos, amp - pos) if amp > pos
          semi = str.byteindex(";", amp + 1)
          if semi && semi < text_end && semi - amp <= 64
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && str.getbyte(ref_start) == 35 # '#'
              cp = self.class._parse_char_ref(str, ref_start + 1, semi)
              if cp && self.class._valid_xml_char?(cp)
                buf << cp
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              else
                record_error("Invalid charRef")
              end
            elsif ref_len == 3 && str.getbyte(ref_start) == 97 && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112
              buf << "&"
              pos = semi + 1
              amp = pos < text_end ? str.byteindex("&", pos) : nil
              next
            elsif ref_len == 2 && str.getbyte(ref_start + 1) == 116
              b0 = str.getbyte(ref_start)
              if b0 == 108
                buf << "<"
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              elsif b0 == 103
                buf << ">"
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            elsif ref_len == 4
              b0 = str.getbyte(ref_start)
              if b0 == 113 && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116
                buf << '"'
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              elsif b0 == 97 && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115
                buf << "'"
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            end

            if ref_len > 0
              name = str.byteslice(ref_start, ref_len)
              if entities && (decl = entities[name])
                if @noent
                  if decl.content
                    expanded = self.class._decode_entities_into(decl.content, @doc, true, method(:record_error))
                    if expanded.byteindex("<")
                      unless buf.empty?
                        append_text_node(parent, buf, line)
                        buf = +""
                      end
                      sub = self.class.new(@doc, expanded, @url, nil, @options)
                      sub.parse_fragment_into(parent, parent)
                      @can_merge_text = 1
                    else
                      buf << expanded
                    end
                  elsif decl.system_id && !decl.system_id.empty?
                    expand_external_entity(parent, buf, decl, line)
                    @can_merge_text = 1
                  end
                else
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  resolved = decl.content ? self.class._decode_entities_into(decl.content, @doc, true, method(:record_error)) : nil
                  parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, resolved, line))
                end
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              else
                record_error("Entity '#{name}' not defined", level: @has_unloaded_ext_dtd ? 1 : 3)
                unless @noent
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, nil, line))
                end
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              end
            else
              record_error("xmlParseEntityRef: no name")
            end
          else
            record_error("xmlParseEntityRef: no name")
          end

          buf << "&"
          pos = amp + 1
          amp = pos < text_end ? str.byteindex("&", pos) : nil
        end

        @next_amp = amp || (pos < text_end ? len : (@next_amp < text_end ? (str.byteindex("&", text_end) || len) : @next_amp))
        buf << str.byteslice(pos, text_end - pos) if pos < text_end
        append_text_node(parent, buf, line) unless buf.empty?
      end

      def emit_text_with_entities(parent, raw, line)
        len = raw.bytesize
        pos = 0
        amp = raw.byteindex("&")
        entities = @doc._entities
        buf = +""

        while amp
          buf << raw.byteslice(pos, amp - pos) if amp > pos
          semi = raw.byteindex(";", amp + 1)
          if semi && semi - amp <= 64
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && raw.getbyte(ref_start) == 35 # '#'
              cp = self.class._parse_char_ref(raw, ref_start + 1, semi)
              if cp && self.class._valid_xml_char?(cp)
                buf << cp
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              else
                record_error("Invalid charRef")
              end
            elsif ref_len == 3 && raw.getbyte(ref_start) == 97 && raw.getbyte(ref_start + 1) == 109 && raw.getbyte(ref_start + 2) == 112
              buf << "&"
              pos = semi + 1
              amp = raw.byteindex("&", pos)
              next
            elsif ref_len == 2 && raw.getbyte(ref_start + 1) == 116
              b0 = raw.getbyte(ref_start)
              if b0 == 108 # 'lt'
                buf << "<"
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              elsif b0 == 103 # 'gt'
                buf << ">"
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              end
            elsif ref_len == 4
              b0 = raw.getbyte(ref_start)
              if b0 == 113 && raw.getbyte(ref_start + 1) == 117 && raw.getbyte(ref_start + 2) == 111 && raw.getbyte(ref_start + 3) == 116
                buf << '"'
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              elsif b0 == 97 && raw.getbyte(ref_start + 1) == 112 && raw.getbyte(ref_start + 2) == 111 && raw.getbyte(ref_start + 3) == 115
                buf << "'"
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              end
            end

            if ref_len > 0
              name = raw.byteslice(ref_start, ref_len)
              if entities && (decl = entities[name])
                if @noent
                  if decl.content
                    expanded = self.class._decode_entities_into(decl.content, @doc, true, method(:record_error))
                    if expanded.byteindex("<")
                      unless buf.empty?
                        append_text_node(parent, buf, line)
                        buf = +""
                      end
                      sub = self.class.new(@doc, expanded, @url, nil, @options)
                      sub.parse_fragment_into(parent, parent)
                    else
                      buf << expanded
                    end
                  elsif decl.system_id && !decl.system_id.empty?
                    expand_external_entity(parent, buf, decl, line)
                  end
                else
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  resolved = decl.content ? self.class._decode_entities_into(decl.content, @doc, true, method(:record_error)) : nil
                  parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, resolved, line))
                end
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              else
                record_error("Entity '#{name}' not defined", level: @has_unloaded_ext_dtd ? 1 : 3)
                unless @noent
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, nil, line))
                end
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              end
            else
              record_error("xmlParseEntityRef: no name")
            end
          else
            record_error("xmlParseEntityRef: no name")
          end

          buf << "&"
          pos = amp + 1
          amp = raw.byteindex("&", pos)
        end

        buf << raw.byteslice(pos, len - pos) if pos < len
        append_text_node(parent, buf, line) unless buf.empty?
      end

      # Scan an XML Name with inline ASCII range checks (0 Array#[]!), hoisted StringExact guard,
      # colon offset tracking (0 byteindex(":")!), and 512-slot direct-mapped Fixnum interning (0 Hash lookups!).
      def scan_name
        str = @str
        len = str.bytesize
        pos = @pos
        start = pos
        key1 = 1
        key2 = 1
        colon = -1

        while pos < len
          b = str.getbyte(pos)
          unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46 || b >= 128
            break
          end
          colon = pos - start if b == 58 && colon < 0
          off = pos - start
          if off < 7
            key1 = (key1 << 8) | b
          elsif off < 14
            key2 = (key2 << 8) | b
          end
          pos += 1
        end

        @pos = pos
        @last_colon = colon
        nlen = pos - start
        return nil if nlen == 0

        if nlen <= 7
          slot = (key1 ^ (key1 >> 10) ^ (key1 >> 20) ^ (key1 >> 30)) & 1023
          return @name1_v[slot] if @name1_k[slot] == key1
          intern_name1(slot, key1, start, nlen)
        elsif nlen <= 14
          h = key1 ^ (key2 << 5) ^ (key2 >> 3)
          slot = (h ^ (h >> 10) ^ (h >> 20) ^ (h >> 30)) & 1023
          return @name2_v[slot] if @name2_k1[slot] == key1 && @name2_k2[slot] == key2
          intern_name2(slot, key1, key2, start, nlen)
        else
          -str.byteslice(start, nlen)
        end
      end

      def intern_name1(slot, key1, start, nlen)
        name1_hash = @cache.name1_hash
        name = name1_hash[key1]
        unless name
          name = -@str.byteslice(start, nlen)
          name1_hash[key1] = name if name1_hash.size < 4096
        end
        @name1_k[slot] = key1
        @name1_v[slot] = name
        name
      end

      def intern_name2(slot, key1, key2, start, nlen)
        name2_hash = @cache.name2_hash
        sub = name2_hash[key1]
        name = sub ? sub[key2] : nil
        unless name
          name = -@str.byteslice(start, nlen)
          if name2_hash.size < 4096
            sub ||= (name2_hash[key1] = {})
            sub[key2] = name if sub.size < 64
          end
        end
        @name2_k1[slot] = key1
        @name2_k2[slot] = key2
        @name2_v[slot]  = name
        name
      end

      def split_qname(qname, colon)
        b1 = (colon + 1 < qname.bytesize) ? qname.getbyte(colon + 1) : 0
        slot = ((qname.getbyte(0) * 31) ^ (b1 * 7) ^ qname.bytesize) & 127
        if @qname_keys[slot].equal?(qname)
          return slot
        end
        qname_hash = @cache.qname_hash
        pair = qname_hash[qname]
        unless pair
          pref = -qname.byteslice(0, colon)
          loc  = -qname.byteslice(colon + 1, qname.bytesize - colon - 1)
          pair = [pref, loc].freeze
          qname_hash[qname] = pair if qname_hash.size < 1024
        end
        @qname_prefs[slot]  = pair[0]
        @qname_locals[slot] = pair[1]
        @qname_keys[slot]   = qname
        slot
      end

      def skip_ws
        str = @str
        len = str.bytesize
        pos = @pos
        while pos < len
          b = str.getbyte(pos)
          break unless b == 32 || b == 10 || b == 13 || b == 9
          pos += 1
        end
        @pos = pos
      end

      # Lean, low-spill start-tag entry:
      # Attribute-less open tags (`<title>`, `<name>`, `<quantity>`, 50%+ of XML!) run in registers with 0 attr overhead!
      def parse_start_tag(parent, is_fragment)
        str = @str
        len = str.bytesize
        tag_pos = @pos
        advance_line_to(tag_pos) if @next_nl < tag_pos
        start_line = @line
        unless @big_lines
          start_line = 65535 if start_line > 65535
        end

        qname = scan_name
        unless qname
          record_error("StartTag: invalid element name")
          return parent
        end
        qcolon = @last_colon

        if @depth == 0
          record_error("Extra content at the end of the document") if @has_root
          @has_root = true
        end

        pos = @pos
        if pos < len && str.getbyte(pos) == 62 # '>' (attribute-less fast path!)
          @pos = pos + 1
          if qcolon < 0
            elem_local = qname
            elem_ns    = @default_ns
          else
            qslot = split_qname(qname, qcolon)
            elem_prefix = @qname_prefs[qslot]
            elem_local  = @qname_locals[qslot]
            elem_ns = @last_ns_prefix.equal?(elem_prefix) ? @last_ns_obj : lookup_active_ns_cached(elem_prefix)
            if elem_ns.nil?
              record_error("Namespace prefix #{elem_prefix} on #{elem_local} is not defined")
              elem_local = qname
            end
          end
          elem_ns = nil if elem_ns && elem_ns.prefix.nil? && elem_ns.href.empty?

          new_depth = @depth + 1
          if @depth > 0
            elem = parent._link_xml_elem_child(@doc, elem_local, nil, elem_ns, nil, start_line)
          else
            elem = XML::Element._fast_new(@doc, elem_local, start_line)
            elem._namespace = elem_ns if elem_ns
            @doc._append_child_fast(elem)
          end
          @depth = new_depth
          @elem_stack[new_depth]  = elem
          @qname_stack[new_depth] = qname
          return elem
        end

        parse_start_tag_attrs(parent, qname, qcolon, start_line)
      end

      def parse_start_tag_attrs(parent, qname, qcolon, start_line)
        str = @str
        len = str.bytesize
        attrs_arr = nil
        elem_ns_defs = nil
        self_closing = false
        ns_pushed = 0
        has_prefixed_attr = false
        has_unresolved_attr = false
        new_depth = @depth + 1
        had_attr = false
        raw_entity_attrs = nil

        while @pos < len
          pos = @pos
          b = str.getbyte(pos)
          ws_seen = false
          while b == 32 || b == 10 || b == 13 || b == 9
            ws_seen = true
            pos += 1
            break if pos >= len
            b = str.getbyte(pos)
          end
          @pos = pos
          break if pos >= len

          if b == 62 # '>'
            @pos = pos + 1
            break
          elsif b == 47 # '/'
            if pos + 1 < len && str.getbyte(pos + 1) == 62 # '/>'
              @pos = pos + 2
              self_closing = true
              break
            else
              record_error("expected '>'")
              @pos = pos + 1
              break
            end
          end

          record_error("attributes construct error") if !ws_seen && had_attr
          had_attr = true

          attr_qname = scan_name
          unless attr_qname
            record_error("attributes construct error")
            gt = str.byteindex(">", @pos)
            @pos = gt ? gt + 1 : len
            break
          end
          acolon = @last_colon

          # Inline '=' and quote fast path (eliminates ALL 3,900+ skip_ws calls/op!)
          pos = @pos
          if pos < len && str.getbyte(pos) == 61 # '='
            pos += 1
          else
            skip_ws
            pos = @pos
            if pos >= len || str.getbyte(pos) != 61
              record_error("Specification mandates value for attribute #{attr_qname}")
              next
            end
            pos += 1
          end

          quote = pos < len ? str.getbyte(pos) : -1
          unless quote == 34 || quote == 39 # '"' or "'"
            @pos = pos
            skip_ws
            pos = @pos
            if pos >= len
              record_error("AttValue: \" or ' expected")
              break
            end
            quote = str.getbyte(pos)
          end

          if quote == 34 || quote == 39
            vstart = pos + 1
            # Single-pass scan + Fixnum pack for <= 7B clean quoted attr values:
            # Eliminates 1,060+ str.byteindex('"') C calls, double-scans, watermark checks, AND extract_clean_attr_val calls!
            pk1 = 1
            vj = vstart
            vlim = vstart + 7
            vlim = len if vlim > len
            found_q = -1
            while vj < vlim
              vb = str.getbyte(vj)
              if vb == quote
                found_q = vj
                break
              end
              if vb == 38 || vb == 10 || vb == 13 || vb == 9
                found_q = -2
                break
              end
              # Stop before any non-ASCII UTF-8 lead byte so `vj` ALWAYS lands on an
              # exact UTF-8 character boundary when passed to `String#byteindex`.
              break if vb >= 128
              pk1 = (pk1 << 8) | vb
              vj += 1
            end

            if found_q >= 0
              @pos = found_q + 1
              vlen = found_q - vstart
              if vlen == 0
                val = ""
              elsif vlen == 1
                val = ASCII_CHARS[pk1 & 255]
              else
                vslot = (pk1 ^ (pk1 >> 10) ^ (pk1 >> 20) ^ (pk1 >> 30)) & 1023
                if @val7_k[vslot] == pk1
                  val = @val7_s[vslot]
                else
                  val = str.byteslice(vstart, vlen).freeze
                  @val7_k[vslot] = pk1
                  @val7_s[vslot] = val
                end
              end
            else
              qend = str.byteindex(quote == 34 ? '"' : "'", vj)
              if qend
                @pos = qend + 1
              else
                record_error("AttValue: #{quote == 34 ? '"' : "'"} expected")
                qend = len
                @pos = len
              end
              if found_q == -2
                val = normalize_attr_value(str.byteslice(vstart, qend - vstart))
              else
                @next_amp = str.byteindex("&", vj) || len if @next_amp < vj
                @next_cr  = str.byteindex("\r", vj) || len if @next_cr < vj
                @next_tab = str.byteindex("\t", vj) || len if @next_tab < vj
                advance_line_to(vj) if @next_nl < vj
                if @next_amp < qend || @next_nl < qend || @next_cr < qend || @next_tab < qend
                  if @next_amp < qend && @next_nl >= qend && @next_cr >= qend && @next_tab >= qend
                    val = decode_attr_entities_inplace(str, vstart, qend, @next_amp)
                  else
                    val = normalize_attr_value(str.byteslice(vstart, qend - vstart))
                  end
                else
                  val = str.byteslice(vstart, qend - vstart)
                end
              end
            end
          else
            val = recover_unquoted_attr_val(pos)
          end

          # Fast xmlns check: byte(0)=='x' && byte(1)=='m' immediately rejects xlink:href in 2 cycles!
          if attr_qname.getbyte(0) == 120 && attr_qname.bytesize >= 5 && attr_qname.getbyte(1) == 109 &&
              (attr_qname.equal?("xmlns") || attr_qname.start_with?("xmlns:"))
            @last_raw_attr_val = nil if @last_raw_attr_val
            ns_obj = push_xmlns_decl(attr_qname, val, new_depth)
            if ns_obj
              (elem_ns_defs ||= []) << ns_obj
              ns_pushed += 1
            end
          elsif acolon < 0
            if attrs_arr
              attrs_arr.push(attr_qname, val, nil, nil)
            else
              attrs_arr = [attr_qname, val, nil, nil]
            end
            if @last_raw_attr_val
              (raw_entity_attrs ||= []).push(attrs_arr.length - 4, @last_raw_attr_val)
              @last_raw_attr_val = nil
            end
          elsif acolon == 0 || acolon + 1 >= attr_qname.bytesize
            record_error("Failed to parse QName '#{attr_qname}'")
          else
            has_prefixed_attr = true
            qslot = split_qname(attr_qname, acolon)
            aprefix = @qname_prefs[qslot]
            alocal  = @qname_locals[qslot]
            ans = @last_ns_prefix.equal?(aprefix) ? @last_ns_obj : lookup_active_ns_cached(aprefix)
            if ans
              if attrs_arr
                attrs_arr.push(alocal, val, ans, nil)
              else
                attrs_arr = [alocal, val, ans, nil]
              end
            else
              has_unresolved_attr = true
              if attrs_arr
                attrs_arr.push(attr_qname, val, nil, nil)
              else
                attrs_arr = [attr_qname, val, nil, nil]
              end
            end
            if @last_raw_attr_val
              (raw_entity_attrs ||= []).push(attrs_arr.length - 4, @last_raw_attr_val)
              @last_raw_attr_val = nil
            end
          end
        end

        # Resolve element QName
        if qcolon < 0
          elem_local = qname
          elem_ns    = @default_ns
        else
          qslot = split_qname(qname, qcolon)
          elem_prefix = @qname_prefs[qslot]
          elem_local  = @qname_locals[qslot]
          elem_ns = @last_ns_prefix.equal?(elem_prefix) ? @last_ns_obj : lookup_active_ns_cached(elem_prefix)
          if elem_ns.nil?
            record_error("Namespace prefix #{elem_prefix} on #{elem_local} is not defined")
            elem_local = qname
          end
        end
        elem_ns = nil if elem_ns && elem_ns.prefix.nil? && elem_ns.href.empty?

        if attrs_arr
          if has_unresolved_attr || (ns_pushed > 0 && has_prefixed_attr)
            resolve_deferred_attr_namespaces(attrs_arr, elem_local)
          end
          check_duplicate_attrs(attrs_arr, attrs_arr.length) if attrs_arr.length > 4
        end

        if @depth > 0
          elem = parent._link_xml_elem_child(@doc, elem_local, attrs_arr, elem_ns, elem_ns_defs, start_line)
        else
          elem = XML::Element._fast_new(@doc, elem_local, start_line)
          elem._attrs     = attrs_arr if attrs_arr
          elem._namespace = elem_ns if elem_ns
          elem._ns_defs   = elem_ns_defs if elem_ns_defs
          @doc._append_child_fast(elem)
        end

        if raw_entity_attrs
          ri = 0
          rlen = raw_entity_attrs.length
          while ri < rlen
            aidx = raw_entity_attrs[ri]
            ans_obj = attrs_arr[aidx + 2]
            @doc._set_attr_raw_value(elem, attrs_arr[aidx], ans_obj ? ans_obj.href : nil, raw_entity_attrs[ri + 1])
            ri += 2
          end
        end

        if self_closing
          pop_namespaces(new_depth) if @ns_top_depth == new_depth
          parent
        else
          @depth = new_depth
          @elem_stack[new_depth]  = elem
          @qname_stack[new_depth] = qname
          elem
        end
      end

      def push_xmlns_decl(attr_qname, val, new_depth)
        ns_prefix = attr_qname.bytesize == 5 ? nil : -attr_qname.byteslice(6, attr_qname.bytesize - 6)
        if @nsclean
          existing_ns = lookup_active_ns(ns_prefix)
          return nil if existing_ns && existing_ns.href == val
        end
        ns_obj = XML::Namespace.new(@doc, ns_prefix, val)
        @ns_prefixes  << ns_prefix
        @ns_objects   << ns_obj
        @ns_depths    << new_depth
        @ns_top_depth = new_depth
        @default_ns   = ns_obj if ns_prefix.nil?
        @last_ns_prefix = nil
        @last_ns_obj    = nil
        ns_obj
      end

      def recover_unquoted_attr_val(pos)
        str = @str
        len = str.bytesize
        record_error("AttValue: \" or ' expected")
        vstart = pos
        while pos < len
          vb = str.getbyte(pos)
          break if vb == 32 || vb == 10 || vb == 13 || vb == 9 || vb == 62 || vb == 47
          pos += 1
        end
        @pos = pos
        normalize_attr_value(str.byteslice(vstart, pos - vstart))
      end

      def resolve_deferred_attr_namespaces(attrs_arr, elem_local)
        i = 0
        alen = attrs_arr.length
        while i < alen
          an  = attrs_arr[i]
          ans = attrs_arr[i + 2]
          if ans
            # Re-resolve in case a later xmlns:prefix on the same element shadowed it
            ap = ans.prefix
            attrs_arr[i + 2] = lookup_active_ns_cached(ap) if ap
          elsif (acolon = an.byteindex(":"))
            qslot = split_qname(an, acolon)
            aprefix = @qname_prefs[qslot]
            alocal  = @qname_locals[qslot]
            resolved = lookup_active_ns_cached(aprefix)
            if resolved
              attrs_arr[i]     = alocal
              attrs_arr[i + 2] = resolved
            else
              record_error("Namespace prefix #{aprefix} for #{alocal} on #{elem_local} is not defined")
            end
          end
          i += 4
        end
      end

      def check_duplicate_attrs(attrs, len)
        i = 0
        while i < len
          n1 = attrs[i]
          n1_len = n1.bytesize
          n1_b0  = n1.getbyte(0)
          ns1 = attrs[i + 2]
          j = i + 4
          while j < len
            n2 = attrs[j]
            if n2.equal?(n1) || (n2.bytesize == n1_len && n2.getbyte(0) == n1_b0 && n2 == n1)
              ns2 = attrs[j + 2]
              same_ns = if ns1.nil?
                ns2.nil?
              else
                ns2 && (ns1.equal?(ns2) || ns1.href == ns2.href)
              end
              if same_ns
                record_error("Attribute #{n1} redefined")
              end
            end
            j += 4
          end
          i += 4
        end
      end

      # Fast single-allocation in-place predefined-entity decoder for attributes without whitespace normalization.
      # Uses ASCII-8BIT bytesplice (O(1) memmove, 0 UTF-8 boundary scans, 0 Method/slice allocations).
      def decode_attr_entities_inplace(str, vstart, qend, first_amp)
        span_len = qend - vstart
        if span_len > 2048
          return normalize_attr_value(str.byteslice(vstart, span_len))
        end

        out = str.byteslice(vstart, span_len)
        is_ascii = @is_ascii
        out.force_encoding(Encoding::ASCII_8BIT) if is_ascii == 0
        shrink = 0
        amp = first_amp
        pos = vstart

        while amp && amp < qend
          ref_start = amp + 1
          if ref_start + 2 < qend
            b0 = str.getbyte(ref_start)
            if b0 == 97 # 'a': &amp; or &apos;
              if ref_start + 3 < qend && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112 && str.getbyte(ref_start + 3) == 59
                out.bytesplice(amp - vstart - shrink, 5, "&")
                shrink += 4
                pos = ref_start + 4
                amp = pos < qend ? str.byteindex("&", pos) : nil
                next
              elsif ref_start + 4 < qend && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115 && str.getbyte(ref_start + 4) == 59
                out.bytesplice(amp - vstart - shrink, 6, "'")
                shrink += 5
                pos = ref_start + 5
                amp = pos < qend ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 108 # 'l': &lt;
              if str.getbyte(ref_start + 1) == 116 && str.getbyte(ref_start + 2) == 59
                out.bytesplice(amp - vstart - shrink, 4, "<")
                shrink += 3
                pos = ref_start + 3
                amp = pos < qend ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 103 # 'g': &gt;
              if str.getbyte(ref_start + 1) == 116 && str.getbyte(ref_start + 2) == 59
                out.bytesplice(amp - vstart - shrink, 4, ">")
                shrink += 3
                pos = ref_start + 3
                amp = pos < qend ? str.byteindex("&", pos) : nil
                next
              end
            elsif b0 == 113 # 'q': &quot;
              if ref_start + 4 < qend && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116 && str.getbyte(ref_start + 4) == 59
                out.bytesplice(amp - vstart - shrink, 6, '"')
                shrink += 5
                pos = ref_start + 5
                amp = pos < qend ? str.byteindex("&", pos) : nil
                next
              end
            end
          end

          # Cold path: numeric char refs, custom entities, or malformed '&'
          return normalize_attr_value(str.byteslice(vstart, span_len))
        end

        out.force_encoding(Encoding::UTF_8) if is_ascii == 0
        @next_amp = amp || (pos < qend ? @len : (@next_amp < qend ? (str.byteindex("&", qend) || @len) : @next_amp))
        out
      end

      def normalize_attr_value(val)
        vlen = val.bytesize
        return val if vlen == 0

        has_amp = false
        has_ws = false
        i = 0
        while i < vlen
          b = val.getbyte(i)
          if b == 38 # '&'
            has_amp = true
          elsif b == 10 || b == 13 || b == 9
            has_ws = true
          end
          i += 1
        end
        return val if !has_amp && !has_ws

        if has_ws
          val.gsub!("\r\n", " ") if val.byteindex("\r\n")
          val.tr!("\r\n\t", "   ")
        end

        if has_amp
          if !@noent && (ents = @doc._entities) && _contains_custom_entity?(val, ents)
            @last_raw_attr_val = val
          end
          val = self.class._decode_entities_into(val, @doc, true, method(:record_error))
          if val.byteindex("\n") || val.byteindex("\t") || val.byteindex("\r")
            @doc._mark_has_ctrl_attr
          end
        end
        val
      end

      def _contains_custom_entity?(val, entities)
        amp = val.byteindex("&")
        while amp
          semi = val.byteindex(";", amp + 1)
          if semi && semi - amp <= 64
            ref_start = amp + 1
            if ref_start < semi && val.getbyte(ref_start) != 35 # '#'
              ename = val.byteslice(ref_start, semi - ref_start)
              return true if !PREDEFINED_ENTITIES.key?(ename) && entities.key?(ename)
            end
          end
          amp = val.byteindex("&", amp + 1)
        end
        false
      end

      # Ultra-fast 1-pass zero-allocation closing tag verification with 0 ZJIT side exits!
      def parse_end_tag(parent, is_fragment)
        str = @str
        len = str.bytesize
        pos = @pos
        min_depth = is_fragment ? 1 : 0

        if @depth > min_depth
          expected = @qname_stack[@depth]
          elen = expected.bytesize
          if pos + elen < len && str.getbyte(pos + elen) == 62 # '>'
            k = 0
            match = true
            while k < elen
              if str.getbyte(pos + k) != expected.getbyte(k)
                match = false
                break
              end
              k += 1
            end
            if match
              @pos = pos + elen + 1
              pop_namespaces(@depth) if @ns_top_depth == @depth
              @depth -= 1
              return @elem_stack[@depth]
            end
          end
        end

        parse_end_tag_slow(parent, is_fragment)
      end

      def parse_end_tag_slow(parent, is_fragment)
        str = @str
        len = str.bytesize
        name_start = @pos
        pos = name_start
        while pos < len
          b = str.getbyte(pos)
          break unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46 || b >= 128
          pos += 1
        end
        name_len = pos - name_start
        @pos = pos

        while @pos < len
          wb = str.getbyte(@pos)
          break unless wb == 32 || wb == 10 || wb == 13 || wb == 9
          @pos += 1
        end

        if @pos < len && str.getbyte(@pos) == 62 # '>'
          @pos += 1
        else
          record_error("expected '>'")
        end

        min_depth = is_fragment ? 1 : 0
        if @depth <= min_depth
          record_error("Extra content at the end of the document")
          return parent
        end

        expected = @qname_stack[@depth]
        if expected.bytesize == name_len
          match = true
          k = 0
          while k < name_len
            if str.getbyte(name_start + k) != expected.getbyte(k)
              match = false
              break
            end
            k += 1
          end
          if match
            pop_namespaces(@depth) if @ns_top_depth == @depth
            @depth -= 1
            return @elem_stack[@depth]
          end
        end

        closing_name = str.byteslice(name_start, name_len)
        record_error("Opening and ending tag mismatch: #{expected} and #{closing_name}")

        idx = @depth - 1
        while idx > min_depth
          if @qname_stack[idx] == closing_name
            d = @depth
            while d >= idx
              pop_namespaces(d) if @ns_top_depth == d
              d -= 1
            end
            @depth = idx - 1
            return @elem_stack[@depth]
          end
          idx -= 1
        end

        parent
      end

      def lookup_active_ns_cached(prefix)
        res = lookup_active_ns(prefix)
        if res
          @last_ns_prefix = prefix
          @last_ns_obj    = res
        end
        res
      end

      def lookup_active_ns(prefix)
        return @doc._xml_namespace if prefix.equal?("xml") || prefix == "xml"

        prefixes = @ns_prefixes
        i = prefixes.length - 1
        while i >= 0
          p = prefixes[i]
          return @ns_objects[i] if p.equal?(prefix) || p == prefix
          i -= 1
        end
        nil
      end

      def pop_namespaces(depth)
        depths = @ns_depths
        return if depths.empty? || depths[-1] != depth

        prefixes = @ns_prefixes
        objects  = @ns_objects
        refreshed_default = false
        while !depths.empty? && depths[-1] == depth
          depths.pop
          pref = prefixes.pop
          objects.pop
          refreshed_default = true if pref.nil?
        end

        @ns_top_depth   = depths.empty? ? -1 : depths[-1]
        @last_ns_prefix = nil
        @last_ns_obj    = nil

        if refreshed_default
          @default_ns = nil
          i = prefixes.length - 1
          while i >= 0
            if prefixes[i].nil?
              @default_ns = objects[i]
              break
            end
            i -= 1
          end
        end
      end

      def parse_comment(parent)
        str = @str
        start = @pos
        advance_line_to(start) if @next_nl < start
        start_line = @line
        close = str.byteindex("-->", start)
        unless close
          record_error("Comment not terminated")
          content = str.byteslice(start, @len - start)
          @pos = @len
        else
          content = str.byteslice(start, close - start)
          if content.byteindex("--")
            record_error("Double hyphen within comment")
          end
          @pos = close + 3
        end
        if @next_cr < @pos
          @next_cr = str.byteindex("\r", start) || @len if @next_cr < start
          if @next_cr < (close || @len)
            content = content.gsub("\r\n", "\n")
            content.tr!("\r", "\n") if content.byteindex("\r")
          end
        end
        parent._append_child_fast(XML::Comment._fast_new(@doc, content, start_line))
      end

      def parse_cdata(parent)
        str = @str
        start = @pos
        advance_line_to(start) if @next_nl < start
        start_line = @line
        close = str.byteindex("]]>", start)
        unless close
          record_error("Sequence ']]>' not found")
          content = str.byteslice(start, @len - start)
          @pos = @len
        else
          content = str.byteslice(start, close - start)
          @pos = close + 3
        end
        if @next_cr < @pos
          @next_cr = str.byteindex("\r", start) || @len if @next_cr < start
          if @next_cr < (close || @len)
            content = content.gsub("\r\n", "\n")
            content.tr!("\r", "\n") if content.byteindex("\r")
          end
        end
        if @nocdata
          @can_merge_text = 1
          append_text_node(parent, content, start_line)
        else
          parent._append_child_fast(XML::CDATA._fast_new(@doc, content, start_line))
        end
      end

      # Zero-Regexp XML declaration & PI parser (0 MatchData & 0 throwaway String allocs on <?xml ...?>!)
      def parse_pi_or_xml_decl(parent, is_fragment)
        str = @str
        pi_start = @pos - 2
        advance_line_to(pi_start) if @next_nl < pi_start
        start_line = @line
        target = scan_name
        unless target
          record_error("ParsePI: PI target expected")
          close = str.byteindex("?>", @pos)
          @pos = close ? close + 2 : @len
          return
        end

        close = str.byteindex("?>", @pos)
        if !is_fragment && pi_start == 0 && @depth == 0 && (target.equal?("xml") || target == "xml") && close
          dstart = @pos
          @pos = close + 2
          # Scan version="..." without Regexp or throwaway slice
          if (vidx = str.byteindex("version", dstart)) && vidx < close
            p = vidx + 7
            while p < close && ((b = str.getbyte(p)) == 32 || b == 9 || b == 10 || b == 13); p += 1; end
            if p < close && str.getbyte(p) == 61
              p += 1
              while p < close && ((b = str.getbyte(p)) == 32 || b == 9 || b == 10 || b == 13); p += 1; end
              if p < close && ((q = str.getbyte(p)) == 34 || q == 39)
                p += 1
                qend = str.byteindex(q == 34 ? '"' : "'", p)
                if qend && qend < close
                  vlen = qend - p
                  unless vlen == 3 && str.getbyte(p) == 49 && str.getbyte(p + 1) == 46 && str.getbyte(p + 2) == 48 # "1.0"
                    @doc._version = str.byteslice(p, vlen)
                  end
                end
              end
            end
          end
          if @doc._encoding.nil? && (eidx = str.byteindex("encoding", dstart)) && eidx < close
            p = eidx + 8
            while p < close && ((b = str.getbyte(p)) == 32 || b == 9 || b == 10 || b == 13); p += 1; end
            if p < close && str.getbyte(p) == 61
              p += 1
              while p < close && ((b = str.getbyte(p)) == 32 || b == 9 || b == 10 || b == 13); p += 1; end
              if p < close && ((q = str.getbyte(p)) == 34 || q == 39)
                p += 1
                qend = str.byteindex(q == 34 ? '"' : "'", p)
                if qend && qend < close
                  @doc._encoding = str.byteslice(p, qend - p)
                end
              end
            end
          end
          return
        end

        unless close
          record_error("ParsePI: PI #{target} never end ...")
          data = str.byteslice(@pos, @len - @pos).lstrip
          @pos = @len
        else
          dstart = @pos
          while dstart < close
            wb = str.getbyte(dstart)
            break unless wb == 32 || wb == 9 || wb == 10 || wb == 13
            dstart += 1
          end
          data = if @pos == close
            nil
          elsif dstart < close
            str.byteslice(dstart, close - dstart)
          else
            ""
          end
          @pos = close + 2
        end

        if target.casecmp?("xml")
          record_error("XML declaration allowed only at the start of the document")
        end
        parent._append_child_fast(XML::ProcessingInstruction._fast_new(@doc, target, data, start_line))
      end

      def parse_doctype(parent)
        skip_ws
        name = scan_name
        unless name
          record_error("xmlParseDocTypeDecl : no DOCTYPE name !")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        skip_ws
        external_id = nil
        system_id = nil

        if @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC"
          @pos += 6
          skip_ws
          external_id = scan_quoted_string
          skip_ws
          system_id = scan_quoted_string
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM"
          @pos += 6
          skip_ws
          system_id = scan_quoted_string
        end

        skip_ws

        dtd = XML::DTD._fast_new(@doc, name, external_id, system_id)
        @doc._internal_subset = dtd
        parent._append_child_fast(dtd)

        if @pos < @len && @str.getbyte(@pos) == 91 # '[' internal subset
          @pos += 1
          parse_internal_subset(dtd)
        end

        skip_ws
        if @pos < @len && @str.getbyte(@pos) == 62 # '>'
          @pos += 1
        else
          record_error("DOCTYPE improperly terminated")
        end

        # Load local external DTD subset when DTDLOAD or DTDVALID is enabled (never over network when NONET is set)
        if system_id && !system_id.empty?
          loaded = if (@options & (OPT_DTDLOAD | OPT_DTDVALID)) != 0
            load_external_dtd(name, external_id, system_id)
          else
            false
          end
          @has_unloaded_ext_dtd = true unless loaded
        end
      end

      def _resolve_local_system_id(system_id, base_hint = nil)
        return nil if system_id.nil? || system_id.empty?
        if (@options & OPT_NONET) != 0 && system_id.match?(/\A[a-zA-Z][a-zA-Z0-9+.-]*:\/\//) && !system_id.start_with?("file://")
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

      def expand_external_entity(parent, buf, decl, line)
        base_hint = @ext_entity_bases ? @ext_entity_bases[decl.name] : nil
        ext_path = _resolve_local_system_id(decl.system_id, base_hint)
        return unless ext_path

        ext_raw = File.binread(ext_path)
        ext_raw = ext_raw.sub(/\A(?:\xEF\xBB\xBF)?<\?xml\b.*?\?>\r?\n?/m, "")
        return if ext_raw.empty?

        unless buf.empty?
          append_text_node(parent, buf, line)
          buf.clear
        end
        sub = self.class.new(@doc, ext_raw, ext_path, nil, @options)
        sub.parse_fragment_into(parent, parent)
      rescue StandardError
        nil
      end

      def load_external_dtd(name, external_id, system_id)
        path = _resolve_local_system_id(system_id)
        return false unless path

        ext_dtd = XML::DTD._fast_new(@doc, name, external_id, system_id)
        @doc._external_subset = ext_dtd
        saved_str = @str
        saved_len = @len
        saved_pos = @pos
        saved_base = @dtd_base_dir
        begin
          dtd_text = File.read(path, encoding: Encoding::UTF_8)
          @str = dtd_text
          @len = dtd_text.bytesize
          @pos = 0
          @dtd_base_dir = File.dirname(path)
          parse_internal_subset(ext_dtd)
          true
        ensure
          @str = saved_str
          @len = saved_len
          @pos = saved_pos
          @dtd_base_dir = saved_base
        end
      rescue StandardError
        nil
      end

      def scan_quoted_string
        return nil if @pos >= @len

        q = @str.getbyte(@pos)
        return nil unless q == 34 || q == 39

        @pos += 1
        start = @pos
        qchar = q == 34 ? '"' : "'"
        qend = @str.byteindex(qchar, start)
        unless qend
          record_error("String not closed")
          val = @str.byteslice(start, @len - start)
          @pos = @len
          return val
        end
        val = @str.byteslice(start, qend - start)
        @pos = qend + 1
        val
      end

      def parse_internal_subset(dtd)
        str = @str
        len = @len

        while @pos < len
          skip_ws
          break if @pos >= len

          b = str.getbyte(@pos)
          if b == 93 # ']'
            @pos += 1
            return
          elsif b == 60 # '<'
            if @pos + 3 < len && str.byteslice(@pos, 4) == "<!--"
              @pos += 4
              close = str.byteindex("-->", @pos)
              @pos = close ? close + 3 : len
            elsif @pos + 2 < len && str.byteslice(@pos, 2) == "<?"
              @pos += 2
              close = str.byteindex("?>", @pos)
              @pos = close ? close + 2 : len
            elsif @pos + 9 < len && str.byteslice(@pos, 9) == "<!ENTITY "
              parse_entity_decl(dtd)
            elsif @pos + 10 < len && str.byteslice(@pos, 10) == "<!ELEMENT "
              parse_element_decl(dtd)
            elsif @pos + 10 < len && str.byteslice(@pos, 10) == "<!ATTLIST "
              parse_attlist_decl(dtd)
            elsif @pos + 11 < len && str.byteslice(@pos, 11) == "<!NOTATION "
              parse_notation_decl(dtd)
            else
              gt = str.byteindex(">", @pos)
              @pos = gt ? gt + 1 : len
            end
          elsif b == 37 # '%' parameter entity reference
            semi = str.byteindex(";", @pos)
            @pos = semi ? semi + 1 : @pos + 1
          else
            @pos += 1
          end
        end
      end

      def parse_entity_decl(dtd)
        @pos += 9 # skip "<!ENTITY "
        skip_ws
        is_param = false
        if @pos < @len && @str.getbyte(@pos) == 37 # '%'
          is_param = true
          @pos += 1
          skip_ws
        end

        name = scan_name
        skip_ws
        unless name
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        ext_id = nil
        sys_id = nil
        content = nil
        etype = if is_param
          XML::EntityDecl::INTERNAL_PARAMETER
        else
          XML::EntityDecl::INTERNAL_GENERAL
        end

        if @pos < @len && (@str.getbyte(@pos) == 34 || @str.getbyte(@pos) == 39)
          content = scan_quoted_string
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM"
          @pos += 6
          skip_ws
          sys_id = scan_quoted_string
          etype = is_param ? XML::EntityDecl::EXTERNAL_PARAMETER : XML::EntityDecl::EXTERNAL_GENERAL_PARSED
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC"
          @pos += 6
          skip_ws
          ext_id = scan_quoted_string
          skip_ws
          sys_id = scan_quoted_string
          etype = is_param ? XML::EntityDecl::EXTERNAL_PARAMETER : XML::EntityDecl::EXTERNAL_GENERAL_PARSED
        end

        skip_ws
        if @pos + 5 <= @len && @str.byteslice(@pos, 5) == "NDATA"
          @pos += 5
          skip_ws
          ndata_name = scan_name
          content = ndata_name
          etype = XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
          skip_ws
        end

        gt = @str.byteindex(">", @pos)
        @pos = gt ? gt + 1 : @len

        # XML 1.0 §4.2 / libxml2: first declaration of an entity wins; duplicates are ignored.
        return if !is_param && dtd._has_entity?(name)

        decl = XML::EntityDecl._fast_new(@doc, name, etype, ext_id, sys_id, content)
        @doc._set_entity(name, decl) unless is_param
        if !is_param && sys_id && @dtd_base_dir
          (@ext_entity_bases ||= {})[name] ||= @dtd_base_dir
        end
        dtd._register_entity(decl) unless is_param
        dtd._append_child_fast(decl)
      end

      def parse_element_decl(dtd)
        decl_start = @pos
        @pos += 10 # skip "<!ELEMENT "
        skip_ws
        name = scan_name
        skip_ws
        gt = @str.byteindex(">", @pos)
        spec_end = gt || @len
        spec = @str.byteslice(@pos, spec_end - @pos).strip
        raw_decl = @str.byteslice(decl_start, (gt ? gt + 1 : @len) - decl_start)
        @pos = gt ? gt + 1 : @len
        return unless name

        prefix = nil
        local = name
        if (ci = name.index(":"))
          prefix = name[0, ci]
          local = name[(ci + 1)..]
        end

        etype, content_model = case spec
        when "EMPTY"
          [XML::ElementDecl::EMPTY, nil]
        when "ANY"
          [XML::ElementDecl::ANY, nil]
        else
          cm = parse_element_content_spec(spec)
          et = spec.include?("#PCDATA") ? XML::ElementDecl::MIXED : XML::ElementDecl::ELEMENT
          [et, cm]
        end

        decl = XML::ElementDecl._fast_new(@doc, local, etype, content_model, prefix, raw_decl)
        dtd._register_element(decl)
        dtd._append_child_fast(decl)
      end

      def parse_element_content_spec(spec)
        s = spec.strip
        return nil if s.empty?

        parse_ec_expr(s, 0)[0]
      end

      def parse_ec_expr(s, pos)
        pos += 1 while pos < s.length && s[pos] =~ /\s/
        if s[pos] == "("
          pos += 1
          items = []
          sep = nil
          while true
            pos += 1 while pos < s.length && s[pos] =~ /\s/
            break if pos >= s.length || s[pos] == ")"

            item, pos = parse_ec_expr(s, pos)
            items << item if item
            pos += 1 while pos < s.length && s[pos] =~ /\s/
            if s[pos] == "," || s[pos] == "|"
              sep ||= s[pos]
              pos += 1
            elsif s[pos] == ")"
              break
            else
              break
            end
          end
          pos += 1 if s[pos] == ")"
          occur, pos = parse_ec_occur(s, pos)

          if items.length == 1
            node = items[0]
            if occur != XML::ElementContent::ONCE
              node = XML::ElementContent.new(
                @doc,
                type: node.type,
                occur: occur,
                name: node.name,
                prefix: node.prefix,
                c1: node.c1,
                c2: node.c2,
              )
            end
            return [node, pos]
          end

          type = sep == "|" ? XML::ElementContent::OR : XML::ElementContent::SEQ
          # Build right-associative binary tree (matching libxml2 xmlElementContent)
          tree = items[-1]
          i = items.length - 2
          while i >= 0
            node_occur = (i == 0) ? occur : XML::ElementContent::ONCE
            tree = XML::ElementContent.new(@doc, type: type, occur: node_occur, c1: items[i], c2: tree)
            i -= 1
          end
          [tree, pos]
        else
          start = pos
          pos += 1 while pos < s.length && s[pos] !~ /[\s,|()*+?]/
          token = s[start...pos]
          occur, pos = parse_ec_occur(s, pos)
          if token == "#PCDATA"
            [XML::ElementContent.new(@doc, type: XML::ElementContent::PCDATA, occur: occur), pos]
          else
            pref = nil
            nm = token
            if (ci = token.index(":"))
              pref = token[0, ci]
              nm = token[(ci + 1)..]
            end
            [XML::ElementContent.new(@doc, type: XML::ElementContent::ELEMENT, occur: occur, name: nm, prefix: pref), pos]
          end
        end
      end

      def parse_ec_occur(s, pos)
        case s[pos]
        when "?" then [XML::ElementContent::OPT, pos + 1]
        when "*" then [XML::ElementContent::MULT, pos + 1]
        when "+" then [XML::ElementContent::PLUS, pos + 1]
        else [XML::ElementContent::ONCE, pos]
        end
      end

      def parse_attlist_decl(dtd)
        decl_start = @pos
        @pos += 10 # skip "<!ATTLIST "
        skip_ws
        elem_name = scan_name
        gt = @str.byteindex(">", @pos)
        body_end = gt || @len
        body = @str.byteslice(@pos, body_end - @pos).strip
        raw_decl = @str.byteslice(decl_start, (gt ? gt + 1 : @len) - decl_start)
        @pos = gt ? gt + 1 : @len
        return unless elem_name

        # Parse one or more (attr_name type default) tuples
        bpos = 0
        blen = body.length
        while bpos < blen
          bpos += 1 while bpos < blen && body[bpos] =~ /\s/
          break if bpos >= blen

          # Attribute name
          nstart = bpos
          bpos += 1 while bpos < blen && body[bpos] !~ /\s/
          aname = body[nstart...bpos]
          bpos += 1 while bpos < blen && body[bpos] =~ /\s/
          break if bpos >= blen

          # Type or enumeration
          enum = []
          atype = nil
          if body[bpos] == "("
            cend = body.index(")", bpos)
            break unless cend
            enum = body[(bpos + 1)...cend].split("|").map(&:strip)
            atype = XML::AttributeDecl::ENUMERATION
            bpos = cend + 1
          else
            tstart = bpos
            bpos += 1 while bpos < blen && body[bpos] !~ /\s/
            tname = body[tstart...bpos]
            atype = XML::AttributeDecl::TYPE_MAP.fetch(tname, XML::AttributeDecl::CDATA)
            if tname == "NOTATION"
              bpos += 1 while bpos < blen && body[bpos] =~ /\s/
              if body[bpos] == "("
                cend = body.index(")", bpos)
                if cend
                  enum = body[(bpos + 1)...cend].split("|").map(&:strip)
                  bpos = cend + 1
                end
              end
            end
          end

          bpos += 1 while bpos < blen && body[bpos] =~ /\s/
          break if bpos >= blen

          # Default declaration
          default_val = nil
          if body[bpos] == "#"
            dstart = bpos
            bpos += 1 while bpos < blen && body[bpos] !~ /\s/
            kw = body[dstart...bpos]
            if kw == "#FIXED"
              bpos += 1 while bpos < blen && body[bpos] =~ /\s/
              if bpos < blen && (body[bpos] == '"' || body[bpos] == "'")
                q = body[bpos]
                qend = body.index(q, bpos + 1)
                if qend
                  default_val = body[(bpos + 1)...qend]
                  bpos = qend + 1
                end
              end
            end
          elsif body[bpos] == '"' || body[bpos] == "'"
            q = body[bpos]
            qend = body.index(q, bpos + 1)
            if qend
              default_val = body[(bpos + 1)...qend]
              bpos = qend + 1
            end
          end

          decl = XML::AttributeDecl._fast_new(@doc, aname, atype, default_val, enum, elem_name, raw_decl)
          dtd._register_attribute(decl)
          dtd._append_child_fast(decl)
          if (ed = dtd.elements[elem_name])
            ed._add_attr_decl(decl)
          end
        end
      end

      def parse_notation_decl(dtd)
        @pos += 11 # skip "<!NOTATION "
        skip_ws
        name = scan_name
        skip_ws
        pub_id = nil
        sys_id = nil
        if @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC"
          @pos += 6
          skip_ws
          pub_id = scan_quoted_string
          skip_ws
          sys_id = scan_quoted_string
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM"
          @pos += 6
          skip_ws
          sys_id = scan_quoted_string
        end
        gt = @str.byteindex(">", @pos)
        @pos = gt ? gt + 1 : @len
        dtd._register_notation(XML::Notation.new(name, pub_id, sys_id)) if name
      end

      def record_error(message, level: 3, code: 1, domain: 1)
        col = (@pos - @line_start) + 1
        err = XML::SyntaxError.new(
          message,
          domain: domain,
          code: code,
          level: level,
          file: @url,
          line: @line,
          column: col,
        )
        @doc.errors << err
        raise err if level >= 2 && !@recover
      end
    end
  end
end
