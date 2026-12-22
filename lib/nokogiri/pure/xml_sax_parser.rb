# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-optimized, low-allocation pure-Ruby XML 1.0 SAX parser supporting both
    # one-shot memory/IO/file parsing and incremental streaming PushParser (even 1-byte chunks).
    class XmlSaxParser
      CHAR_CLASS        = XmlParser::CHAR_CLASS
      MASK_WS           = XmlParser::MASK_WS
      MASK_NAME_START   = XmlParser::MASK_NAME_START
      MASK_NAME_CHAR    = XmlParser::MASK_NAME_CHAR
      ATTR_SPECIAL_BYTE = XmlParser::ATTR_SPECIAL_BYTE
      PREDEFINED        = XmlParser::PREDEFINED_ENTITIES
      XML_NS_URI        = XML::Node::XML_NS_URI
      ATTR_STRUCT       = XML::SAX::Parser::Attribute
      EMPTY_ARR         = [].freeze
      OPT_RECOVER       = XML::ParseOptions::RECOVER
      MAX_DEPTH         = 256

      class << self
        def handler_caps_for(handler)
          if handler.singleton_methods(false).empty?
            klass = handler.class
            cache = Thread.current[:nokogiri_sax_caps_cache] || (Thread.current[:nokogiri_sax_caps_cache] = {})
            cached = cache[klass]
            return cached if cached

            caps = compute_caps(handler)
            cache[klass] = caps if cache.size < 256
            caps
          else
            compute_caps(handler)
          end
        end

        def compute_caps(h)
          base = XML::SAX::Document
          has_mm = begin
            mm_owner = h.method(:method_missing).owner
            mm_owner != BasicObject && mm_owner != Kernel
          rescue NameError
            false
          end

          if has_mm
            return [true, false, true, false, true, true, true, true, true, true, true, true, true, true].freeze
          end

          s_ns = method_overridden?(h, :start_element_namespace, base)
          e_ns = method_overridden?(h, :end_element_namespace, base)
          [
            s_ns,
            !s_ns && method_overridden?(h, :start_element, base),
            e_ns,
            !e_ns && method_overridden?(h, :end_element, base),
            method_overridden?(h, :characters, base),
            method_overridden?(h, :comment, base),
            method_overridden?(h, :cdata_block, base),
            method_overridden?(h, :processing_instruction, base),
            method_overridden?(h, :xmldecl, base),
            method_overridden?(h, :start_document, base),
            method_overridden?(h, :end_document, base),
            method_overridden?(h, :reference, base),
            method_overridden?(h, :error, base),
            method_overridden?(h, :warning, base),
          ].freeze
        end

        def method_overridden?(obj, sym, base)
          return false unless obj.respond_to?(sym)
          obj.method(sym).owner != base
        end
      end

      # Shape-stable state: every ivar initialized once in fixed order
      def initialize(handler, explicit_encoding, replace_entities, recovery, push_mode)
        @handler           = handler
        @explicit_encoding = explicit_encoding
        @replace_entities  = replace_entities ? true : false
        @recovery          = recovery ? true : false
        @push_mode         = push_mode ? true : false

        # Handler callback capability flags (loaded once from class cache)
        @cb_start_ns       = false
        @cb_start          = false
        @cb_end_ns         = false
        @cb_end            = false
        @cb_chars          = false
        @cb_comment        = false
        @cb_cdata          = false
        @cb_pi             = false
        @cb_xmldecl        = false
        @cb_start_doc      = false
        @cb_end_doc        = false
        @cb_ref            = false
        @cb_error          = false
        @cb_warning        = false
        @caps_ready        = false

        # Scanner buffer state
        @str               = ""
        @len               = 0
        @pos               = 0
        @line              = 1
        @line_start        = 0
        @line_scanned_pos  = 0
        @base_url          = nil

        # Next-special-byte SIMD watermarks (O(1) Fixnum compare replaces per-byte text scanning!)
        @next_amp          = 0
        @next_cr           = 0

        # Open element stack (parallel arrays)
        @qname_stack       = []
        @local_stack       = []
        @prefix_stack      = []
        @uri_stack         = []
        @depth             = 0

        # Scoped namespace stack (parallel arrays + Fixnum @ns_top_depth sentinel!)
        @ns_prefixes       = []
        @ns_uris           = []
        @ns_depths         = []
        @ns_top_depth      = 0
        @default_ns_uri    = nil

        # Lossless 7-bit Fixnum-packed name interning pools (0 String allocs for ASCII names <= 16 bytes!)
        @name_pool         = {}
        @name_pool2        = {}
        @qname_split       = {}

        # DTD entity declarations: name => [:internal | :external, value_or_sysid]
        @entities          = nil
        @param_entities    = nil
        @default_attrs     = nil
        @attlist_non_cdata = nil
        @entity_exp_bytes  = 0
        @entity_exp_depth  = 0
        @enc_conv          = nil
        @has_external_dtd  = false

        # Document lifecycle flags
        @doc_started       = false
        @doc_ended         = false
        @has_root          = false
        @stopped           = false
        @any_input         = false
        @at_doc_start      = true

        # Streaming / PushParser state
        @raw_buf           = push_mode ? String.new(encoding: Encoding::ASCII_8BIT) : nil
        @stream_enc        = explicit_encoding
        @enc_resolved      = false
        @fatal_error       = nil
        @pending_attrs     = []
        @pending_ns        = []
      end

      # Lazy line/column computation: O(0) cost unless actually queried or an error occurs!
      def line
        sync_line_info
        @line
      end

      def column
        sync_line_info
        col = @pos - @line_start
        col < 0 ? 0 : col
      end

      def set_push_options(options_int, replace_entities, handler)
        @recovery = (options_int & OPT_RECOVER) != 0
        @replace_entities = replace_entities ? true : false
        unless handler.equal?(@handler)
          @handler = handler
          @caps_ready = false
        end
      end

      # --- One-shot Memory Parsing ---
      def parse_memory(input, base_url = nil)
        @base_url = base_url
        detect_handler_caps
        @any_input = true

        prepared = prepare_memory_input(input)
        return nil unless prepared

        @str = prepared
        @len = prepared.bytesize
        @pos = 0
        @line = 1
        @line_start = 0
        @line_scanned_pos = 0
        @next_amp = prepared.byteindex("&") || @len
        @next_cr  = prepared.byteindex("\r") || @len

        parse_prolog_xmldecl
        fire_start_document unless @doc_started

        unless @stopped
          while @pos < @len && !@stopped
            scan_loop_memory
          end
        end

        finish_document
        nil
      end

      # --- Incremental Streaming IO Parsing (O(1) buffer memory, emits callbacks before EOF) ---
      def parse_io(io, base_url = nil)
        @base_url = base_url || (io.respond_to?(:path) ? io.path : nil)
        @raw_buf = String.new(encoding: Encoding::ASCII_8BIT)
        detect_handler_caps

        mode, reusable = classify_stream_io(io)
        if mode == :readpartial
          if reusable
            buf = String.new(capacity: 16384, encoding: Encoding::ASCII_8BIT)
            while !@stopped && !@doc_ended
              begin
                chunk = io.readpartial(16384, buf)
              rescue EOFError
                break
              end
              break if chunk.nil?
              next if chunk.empty?
              push_write(chunk, false)
            end
          else
            while !@stopped && !@doc_ended
              begin
                chunk = io.readpartial(16384)
              rescue EOFError
                break
              end
              break if chunk.nil?
              next if chunk.empty?
              push_write(chunk, false)
            end
          end
        else
          arity = io.method(:read).arity
          if arity == 0
            data = io.read
            push_write(data, false) if data && !data.empty?
          else
            while !@stopped && !@doc_ended
              chunk = io.read(16384)
              break if chunk.nil? || chunk.empty?
              push_write(chunk, false)
            end
          end
        end

        if @stopped
          finish_document unless @doc_ended
        elsif !@doc_ended
          push_write("", true)
        end
        nil
      end

      # --- Incremental Streaming PushParser ---
      def push_write(chunk, last_chunk)
        raise @fatal_error if @fatal_error

        detect_handler_caps unless @caps_ready

        if chunk.nil?
          return nil unless last_chunk
          chunk = ""
        else
          unless chunk.is_a?(String)
            raise TypeError, "no implicit conversion of #{chunk.class} into String" unless chunk.respond_to?(:to_str)
            chunk = chunk.to_str
          end
        end

        unless chunk.empty?
          @any_input = true
          if chunk.encoding == Encoding::ASCII_8BIT
            @raw_buf << chunk
          else
            @raw_buf << chunk.b
          end
        end

        return nil if @doc_ended

        unless @enc_resolved
          if @raw_buf.bytesize == 0
            if last_chunk
              @enc_resolved = true
              fire_start_document
              record_error("Document is empty")
              finish_document
              return nil
            end
            return nil
          end

          unless last_chunk
            rlen = @raw_buf.bytesize
            b0 = @raw_buf.getbyte(0)
            if b0 == 0xEF || b0 == 0xFF || b0 == 0xFE || b0 == 0x00
              return nil if rlen < 4
            elsif b0 == 60 # '<'
              return nil if rlen < 2
              b1 = @raw_buf.getbyte(1)
              if b1 == 0x00
                return nil if rlen < 4
              elsif b1 == 63 # '<?'
                if @push_mode || @explicit_encoding.nil?
                  return nil unless @raw_buf.byteindex("?>")
                end
              end
            end
          end

          resolve_stream_encoding
          @enc_resolved = true
        end

        decode_raw_buf_into_str(last_chunk)
        @next_amp = @str.byteindex("&", @pos) || @len
        @next_cr  = @str.byteindex("\r", @pos) || @len

        if !@stopped && @at_doc_start && (@len > 0 || last_chunk)
          if !last_chunk && @len < 5 && "<?xml".start_with?(@str)
            return nil
          end
          if @len >= 5 && @str.getbyte(0) == 60 && @str.getbyte(1) == 63 && @str.byteslice(0, 5) == "<?xml"
            if !last_chunk && !@str.byteindex("?>", 5)
              return nil
            end
            parse_prolog_xmldecl
          end
          @at_doc_start = false
          fire_start_document unless @doc_started
        end

        unless @stopped
          while @pos < @len && !@stopped
            break if scan_loop_stream(last_chunk) != 1
          end
        end

        if @pos > 0
          sync_line_info
          if @pos >= @len
            @line_start -= @len
            @str = +""
            @len = 0
            @pos = 0
            @line_scanned_pos = 0
          else
            @line_start -= @pos
            @str = @str.byteslice(@pos, @len - @pos)
            @len = @str.bytesize
            @pos = 0
            @line_scanned_pos = 0
          end
        end

        if last_chunk
          if !@any_input && !@doc_started
            fire_start_document
          end
          if !@has_root && !@stopped && !@any_input
            record_error("Document is empty")
          end
          finish_document
        end

        nil
      end

      private

      def sync_line_info
        target = @pos
        from = @line_scanned_pos
        return if from >= target

        str = @str
        nl = str.byteindex("\n", from)
        while nl && nl < target
          @line += 1
          @line_start = nl + 1
          nl = str.byteindex("\n", nl + 1)
        end
        @line_scanned_pos = target
      end

      def detect_handler_caps
        caps = self.class.handler_caps_for(@handler)
        @cb_start_ns  = caps[0]
        @cb_start     = caps[1]
        @cb_end_ns    = caps[2]
        @cb_end       = caps[3]
        @cb_chars     = caps[4]
        @cb_comment   = caps[5]
        @cb_cdata     = caps[6]
        @cb_pi        = caps[7]
        @cb_xmldecl   = caps[8]
        @cb_start_doc = caps[9]
        @cb_end_doc   = caps[10]
        @cb_ref       = caps[11]
        @cb_error     = caps[12]
        @cb_warning   = caps[13]
        @caps_ready   = true
      end

      def fire_start_document
        return if @doc_started
        @doc_started = true
        @handler.start_document if @cb_start_doc
      end

      def finish_document
        return if @doc_ended
        unless @stopped
          if @depth > 0
            unclosed = @qname_stack[@depth - 1]
            sync_line_info
            record_error("Premature end of data in tag #{unclosed} line #{@line}")
          elsif !@has_root && @any_input
            record_error("Document is empty") unless @push_mode == false && @doc_started && @len > 0 && @pos == @len && @has_root
          end
        end
        @doc_ended = true
        @handler.end_document if @cb_end_doc
      end

      # --- Encoding Preparation (One-shot Memory) ---
      def prepare_memory_input(input)
        explicit = @explicit_encoding
        ilen = input.bytesize

        b0 = input.getbyte(0)
        b1 = ilen > 1 ? input.getbyte(1) : -1
        b2 = ilen > 2 ? input.getbyte(2) : -1

        bom_enc = nil
        bom_skip = 0
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          bom_enc = Encoding::UTF_8
          bom_skip = 3
        elsif b0 == 0xFF && b1 == 0xFE
          if ilen >= 4 && input.getbyte(2) == 0 && input.getbyte(3) == 0
            bom_enc = Encoding::UTF_32LE
            bom_skip = 4
          else
            bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && b1 == 0xFF
          bom_enc = Encoding::UTF_16BE
          bom_skip = 2
        elsif b0 == 0 && b1 == 0 && ilen >= 4 && input.getbyte(2) == 0xFE && input.getbyte(3) == 0xFF
          bom_enc = Encoding::UTF_32BE
          bom_skip = 4
        elsif b0 == 0x3C && b1 == 0x00
          bom_enc = Encoding::UTF_16LE
        elsif b0 == 0x00 && b1 == 0x3C
          bom_enc = Encoding::UTF_16BE
        end

        work = bom_skip > 0 ? input.byteslice(bom_skip, ilen - bom_skip) : input

        if explicit
          if explicit == Encoding::UTF_8 || explicit == Encoding::US_ASCII
            return work if work.encoding == Encoding::UTF_8 && work.valid_encoding?

            s = work.encoding == Encoding::UTF_8 ? work : work.dup.force_encoding(Encoding::UTF_8)
            return validate_or_scrub_utf8(s)
          else
            return transcode_bytes_to_utf8(work, explicit)
          end
        end

        if bom_enc && bom_enc != Encoding::UTF_8
          return transcode_bytes_to_utf8(work, bom_enc)
        end

        decl_enc = sniff_xml_decl_encoding(work)
        if decl_enc && !decl_enc.casecmp?("UTF-8") && !decl_enc.casecmp?("UTF8")
          resolved = EncodingHandler.resolve_encoding(decl_enc)
          if resolved && resolved != Encoding::UTF_8
            return transcode_bytes_to_utf8(work, resolved)
          end
        end

        return work if work.encoding == Encoding::UTF_8 && work.valid_encoding?
        return work.dup.force_encoding(Encoding::UTF_8) if work.encoding == Encoding::US_ASCII && work.valid_encoding?

        s = work.dup.force_encoding(Encoding::UTF_8)
        validate_or_scrub_utf8(s)
      end

      def validate_or_scrub_utf8(s)
        return s if s.valid_encoding?

        fire_start_document unless @doc_started
        record_error("Invalid bytes in character encoding")
        return nil if @stopped && !@recovery

        s.scrub
      end

      def transcode_bytes_to_utf8(bytes, source_enc)
        s = bytes.encoding == source_enc ? bytes : bytes.dup.force_encoding(source_enc)
        s.encode(Encoding::UTF_8)
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError, Encoding::ConverterNotFoundError
        fire_start_document unless @doc_started
        record_error("Invalid bytes in character encoding")
        return nil if @stopped && !@recovery

        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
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

      # --- Streaming Encoding Helpers (PushParser & Streaming parse_io/parse_file) ---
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

      def resolve_stream_encoding
        raw = @raw_buf
        rlen = raw.bytesize
        b0 = raw.getbyte(0)
        b1 = rlen > 1 ? raw.getbyte(1) : -1
        b2 = rlen > 2 ? raw.getbyte(2) : -1

        bom_skip = 0
        bom_enc = nil
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          bom_enc = Encoding::UTF_8
          bom_skip = 3
        elsif b0 == 0xFF && b1 == 0xFE
          if rlen >= 4 && raw.getbyte(2) == 0 && raw.getbyte(3) == 0
            bom_enc = Encoding::UTF_32LE
            bom_skip = 4
          else
            bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && b1 == 0xFF
          bom_enc = Encoding::UTF_16BE
          bom_skip = 2
        elsif b0 == 0 && b1 == 0 && rlen >= 4 && raw.getbyte(2) == 0xFE && raw.getbyte(3) == 0xFF
          bom_enc = Encoding::UTF_32BE
          bom_skip = 4
        elsif b0 == 0x3C && b1 == 0x00
          bom_enc = (rlen >= 4 && raw.getbyte(2) == 0 && raw.getbyte(3) == 0) ? Encoding::UTF_32LE : Encoding::UTF_16LE
        elsif b0 == 0x00 && b1 == 0x3C
          bom_enc = Encoding::UTF_16BE
        elsif b0 == 0 && b1 == 0 && rlen >= 4 && raw.getbyte(2) == 0 && raw.getbyte(3) == 0x3C
          bom_enc = Encoding::UTF_32BE
        end

        if bom_skip > 0
          @raw_buf = raw.byteslice(bom_skip, rlen - bom_skip)
          raw = @raw_buf
        end

        if !@push_mode && @explicit_encoding
          @stream_enc = @explicit_encoding
        elsif bom_enc && bom_enc != Encoding::UTF_8
          @stream_enc = bom_enc
        else
          decl_enc = sniff_xml_decl_encoding(raw)
          if decl_enc
            @stream_enc = EncodingHandler.resolve_encoding(decl_enc) || @explicit_encoding || Encoding::UTF_8
          elsif @explicit_encoding
            @stream_enc = @explicit_encoding
          else
            @stream_enc = Encoding::UTF_8
          end
        end
      end

      def decode_raw_buf_into_str(last_chunk)
        raw = @raw_buf
        rlen = raw.bytesize
        return if rlen == 0

        enc = @stream_enc || Encoding::UTF_8
        if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
          take = rlen
          unless last_chunk
            tail = incomplete_utf8_tail_bytes(raw, rlen)
            take = rlen - tail
            return if take == 0
          end

          slice = take == rlen ? raw : raw.byteslice(0, take)
          @raw_buf = take == rlen ? String.new(encoding: Encoding::ASCII_8BIT) : raw.byteslice(take, rlen - take)

          s = slice.force_encoding(Encoding::UTF_8)
          unless s.valid_encoding?
            fire_start_document unless @doc_started
            record_error("Invalid byte in UTF-8 input")
            return if @stopped && !@recovery
            s = s.scrub
          end

          if @len == 0
            @str = s
            @len = s.bytesize
            @pos = 0
          else
            @str = @str.frozen? ? (@str + s) : (@str << s)
            @len = @str.bytesize
          end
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
              fire_start_document unless @doc_started
              record_error("Invalid byte in #{enc.name} input")
              return if @stopped && !@recovery
              s << "\uFFFD"
            end
          end
          return if s.empty?

          if @len == 0
            @str = s
            @len = s.bytesize
            @pos = 0
          else
            @str = @str.frozen? ? (@str + s) : (@str << s)
            @len = @str.bytesize
          end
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

      # --- XML Declaration at Start of Document ---
      def parse_prolog_xmldecl
        str = @str
        len = @len
        return unless len >= 5 && str.getbyte(0) == 60 && str.getbyte(1) == 63 &&
          str.getbyte(2) == 120 && str.getbyte(3) == 109 && str.getbyte(4) == 108

        b5 = len > 5 ? str.getbyte(5) : -1
        return unless b5 == 32 || b5 == 9 || b5 == 10 || b5 == 13

        close = str.byteindex("?>", 6)
        unless close
          record_error("Blank needed here")
          @pos = len
          return
        end

        @pos = close + 2
        return unless @cb_xmldecl

        data = str.byteslice(6, close - 6)
        version = nil
        encoding = nil
        standalone = nil

        if (m = /version\s*=\s*(['"])([^'"]+)\1/.match(data))
          version = m[2]
        end
        if (m = /encoding\s*=\s*(['"])([^'"]+)\1/.match(data))
          encoding = m[2]
        end
        if (m = /standalone\s*=\s*(['"])([^'"]+)\1/.match(data))
          standalone = m[2]
        end

        @handler.xmldecl(version, encoding, standalone)
      end

      # --- Ultra-Fast One-Shot Memory Scanning Loop (0 streaming branches, 0 per-byte text scanning!) ---
      def scan_loop_memory
        str = @str
        len = @len
        table = CHAR_CLASS
        budget = 256

        while @pos < len
          return nil if @stopped
          budget -= 1
          return nil if budget < 0

          pos = @pos
          b = str.getbyte(pos)

          if b == 60 # '<'
            if pos + 1 >= len
              record_error("Couldn't find end of Start Tag")
              @pos = len
              return
            end

            b1 = str.getbyte(pos + 1)
            if b1 == 47 # '</'
              @pos = pos + 2
              parse_end_tag
            elsif (table[b1] & MASK_NAME_START) != 0
              @pos = pos + 1
              parse_start_tag
            elsif b1 == 33 # '<!'
              if pos + 3 < len && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45
                close = str.byteindex("-->", pos + 4)
                @pos = pos + 4
                parse_comment(close)
              elsif pos + 8 < len && str.getbyte(pos + 2) == 91 && str.byteslice(pos + 2, 7) == "[CDATA["
                close = str.byteindex("]]>", pos + 9)
                @pos = pos + 9
                parse_cdata(close)
              elsif pos + 8 < len && str.getbyte(pos + 2) == 68 && str.byteslice(pos + 2, 7) == "DOCTYPE"
                @pos = pos + 9
                parse_doctype
              else
                record_error("StartTag: invalid element name")
                @pos = pos + 1
              end
            elsif b1 == 63 # '<?'
              close = str.byteindex("?>", pos + 2)
              @pos = pos + 2
              parse_pi(close)
            else
              record_error("StartTag: invalid element name")
              @pos = pos + 1
            end
          else
            # Fast path for indentation whitespace "\n" + spaces before "<" (ZERO C byteindex calls!)
            if b == 10 && @depth > 0
              i = pos + 1
              while i < len && str.getbyte(i) == 32 # ' '
                i += 1
              end
              if i < len && str.getbyte(i) == 60 # '<'
                @pos = i
                @handler.characters(str.byteslice(pos, i - pos)) if @cb_chars
                next
              end
            end

            # Text span: O(1) SIMD memchr + O(1) Fixnum watermark checks! ZERO per-byte loop!
            lt = str.byteindex("<", pos)
            text_end = lt ? lt : len
            @pos = text_end

            if @depth == 0
              i = pos
              while i < text_end
                if (table[str.getbyte(i)] & MASK_WS) == 0
                  record_error("Extra content at the end of the document")
                  break
                end
                i += 1
              end
            else
              # Advance @next_amp only if we passed it (runs ONCE per '&' in the entire file!)
              if @next_amp < pos
                @next_amp = str.byteindex("&", pos) || len
              end

              if @next_amp < text_end
                # Text contains '&': check '\r' too
                has_cr = false
                if @next_cr < pos
                  @next_cr = str.byteindex("\r", pos) || len
                end
                has_cr = true if @next_cr < text_end
                emit_text_span_with_entities(pos, text_end, has_cr)
              elsif @cb_chars
                if @next_cr < pos
                  @next_cr = str.byteindex("\r", pos) || len
                end
                if @next_cr < text_end
                  raw = str.byteslice(pos, text_end - pos)
                  raw.gsub!("\r\n", "\n")
                  raw.tr!("\r", "\n") if raw.byteindex("\r")
                  @handler.characters(raw)
                else
                  @handler.characters(str.byteslice(pos, text_end - pos))
                end
              end
            end
          end
        end
      end

      # --- Streaming Scanning Loop (PushParser) ---
      def scan_loop_stream(eof)
        str = @str
        len = @len
        table = CHAR_CLASS
        budget = 256

        while @pos < len
          return 0 if @stopped
          budget -= 1
          return 1 if budget < 0

          pos = @pos
          b = str.getbyte(pos)

          if b == 60 # '<'
            if pos + 1 >= len
              return unless eof
              record_error("Couldn't find end of Start Tag")
              @pos = len
              return
            end

            b1 = str.getbyte(pos + 1)
            if b1 == 47 # '</'
              if !eof && !str.byteindex(">", pos + 2)
                return
              end
              @pos = pos + 2
              parse_end_tag
            elsif b1 == 33 # '<!'
              if pos + 2 >= len
                return unless eof
                record_error("StartTag: invalid element name")
                @pos = pos + 1
                next
              end
              b2 = str.getbyte(pos + 2)
              if b2 == 45 # '<!-'
                if pos + 3 >= len
                  return unless eof
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                  next
                end
                if str.getbyte(pos + 3) == 45
                  close = str.byteindex("-->", pos + 4)
                  return if !close && !eof
                  @pos = pos + 4
                  parse_comment(close)
                else
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                end
              elsif b2 == 91 # '<!['
                if pos + 8 >= len
                  return unless eof
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                  next
                end
                if str.byteslice(pos + 2, 7) == "[CDATA["
                  close = str.byteindex("]]>", pos + 9)
                  return if !close && !eof
                  @pos = pos + 9
                  parse_cdata(close)
                else
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                end
              elsif b2 == 68 # '<!D'
                if pos + 8 >= len
                  return unless eof
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                  next
                end
                if str.byteslice(pos + 2, 7) == "DOCTYPE"
                  return if !eof && !doctype_complete?(str, pos + 9, len)
                  @pos = pos + 9
                  parse_doctype
                else
                  record_error("StartTag: invalid element name")
                  @pos = pos + 1
                end
              else
                record_error("StartTag: invalid element name")
                @pos = pos + 1
              end
            elsif b1 == 63 # '<?'
              close = str.byteindex("?>", pos + 2)
              return if !close && !eof
              @pos = pos + 2
              parse_pi(close)
            elsif (table[b1] & MASK_NAME_START) != 0
              return if !eof && !start_tag_complete?(str, pos + 1, len)
              @pos = pos + 1
              parse_start_tag
            else
              record_error("StartTag: invalid element name")
              @pos = pos + 1
            end
          else
            lt = str.byteindex("<", pos)
            text_end = lt ? lt : len

            if !eof && lt.nil?
              text_end = safe_streaming_text_end(str, pos, text_end)
              return if text_end == pos
            end

            @pos = text_end

            if @depth == 0
              i = pos
              while i < text_end
                if (table[str.getbyte(i)] & MASK_WS) == 0
                  record_error("Extra content at the end of the document")
                  break
                end
                i += 1
              end
            else
              if @next_amp < pos
                @next_amp = str.byteindex("&", pos) || len
              end
              if @next_cr < pos
                @next_cr = str.byteindex("\r", pos) || len
              end

              if @next_amp < text_end
                emit_text_span_with_entities(pos, text_end, @next_cr < text_end)
              elsif @cb_chars
                if @next_cr < text_end
                  raw = str.byteslice(pos, text_end - pos)
                  raw.gsub!("\r\n", "\n")
                  raw.tr!("\r", "\n") if raw.byteindex("\r")
                  @handler.characters(raw)
                else
                  @handler.characters(str.byteslice(pos, text_end - pos))
                end
              end
            end
          end
        end
      end

      def safe_streaming_text_end(str, pos, text_end)
        if text_end > pos && str.getbyte(text_end - 1) == 13
          text_end -= 1
        end
        limit = text_end - 64
        limit = pos if limit < pos
        i = text_end - 1
        while i >= limit
          b = str.getbyte(i)
          if b == 59
            break
          elsif b == 38
            return i
          end
          i -= 1
        end
        text_end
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
          elsif in_subset && b == 60 && i + 3 < len && str.getbyte(i + 1) == 33 && str.getbyte(i + 2) == 45 && str.getbyte(i + 3) == 45 # '<!--'
            close = str.byteindex("-->", i + 4)
            return false unless close
            i = close + 3
            next
          elsif in_subset && b == 60 && i + 1 < len && str.getbyte(i + 1) == 63 # '<?'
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

      # --- 7-bit Lossless Fixnum-Packed Name Interning (up to 8 ASCII bytes in ONE Fixnum!) ---
      def scan_name
        str = @str
        len = @len
        pos = @pos
        start = pos
        table = CHAR_CLASS

        key1 = 1
        ascii = true
        while pos < len
          b = str.getbyte(pos)
          break if (table[b] & MASK_NAME_CHAR) == 0
          if b >= 128
            ascii = false
          elsif pos - start < 8
            key1 = (key1 << 7) | b
          end
          pos += 1
        end

        @pos = pos
        nlen = pos - start
        return nil if nlen == 0

        if ascii && nlen <= 8
          pool = @name_pool
          cached = pool[key1]
          return cached if cached

          name = -str.byteslice(start, nlen)
          pool[key1] = name
          name
        else
          scan_name_long(str, start, nlen, key1, ascii)
        end
      end

      # Separated cold path so scan_name stays tiny, monomorphic, and zero-exit!
      def scan_name_long(str, start, nlen, key1, ascii)
        if ascii && nlen <= 16
          key2 = 1
          i = start + 8
          e = start + nlen
          while i < e
            key2 = (key2 << 7) | str.getbyte(i)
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
          name = -str.byteslice(start, nlen)
          sub[key2] = name
          name
        else
          -str.byteslice(start, nlen)
        end
      end

      def skip_ws
        str = @str
        len = @len
        pos = @pos
        table = CHAR_CLASS
        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        @pos = pos
      end

      # --- Start Tag (fully inlined name scan, zero scan_name calls, local `pos` register!) ---
      def parse_start_tag
        str = @str
        len = @len
        table = CHAR_CLASS
        pos = @pos
        pool = @name_pool

        # Inlined element name scan + 7-bit Fixnum packing (0 method calls, 0 @pos stores!)
        ns = pos
        key1 = 1
        qname_colon = -1
        ascii = true
        while pos < len
          nb = str.getbyte(pos)
          break unless (nb >= 97 && nb <= 122) || (table[nb] & MASK_NAME_CHAR) != 0
          qname_colon = pos - ns if qname_colon < 0 && nb == 58
          if nb >= 128
            ascii = false
          elsif pos - ns < 8
            key1 = (key1 << 7) | nb
          end
          pos += 1
        end
        nl = pos - ns
        if nl == 0
          @pos = pos
          record_error("StartTag: invalid element name")
          return
        end

        qname = if ascii && nl <= 8
          pool[key1] || (pool[key1] = -str.byteslice(ns, nl))
        else
          scan_name_long(str, ns, nl, key1, ascii)
        end

        if @depth == 0
          if @has_root
            @pos = pos
            record_error("Extra content at the end of the document")
            return if @stopped
          end
          @has_root = true
        elsif !@push_mode && @depth > MAX_DEPTH
          @pos = pos
          record_error("Excessive depth in document: #{@depth} use XML_PARSE_HUGE option\n")
          @stopped = true
          @pos = len
          return
        end

        fast_v1 = @cb_start && !@cb_start_ns

        # Instant fast path for attribute-less start tags like <name>, <email>, <items>, <title>, <quantity> (~50% of all tags!)
        if fast_v1 && pos < len && str.getbyte(pos) == 62 # '>'
          @pos = pos + 1
          @handler.start_element(qname, EMPTY_ARR)
          d = @depth
          @qname_stack[d] = qname
          @depth = d + 1
          return
        end

        v1_attrs = nil
        v1_ns    = nil

        pending_attrs = nil
        pending_ns    = nil
        if @cb_start_ns
          pending_attrs = @pending_attrs
          pending_attrs.clear unless pending_attrs.empty?
          pending_ns = @pending_ns
          pending_ns.clear unless pending_ns.empty?
        end

        ns_pushed = 0
        self_closing = false
        new_depth = @depth + 1
        seen_xmlns = nil
        non_cdata_map = @attlist_non_cdata ? @attlist_non_cdata[qname] : nil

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
            pos += 1
            break
          elsif b == 47 # '/'
            if pos + 1 < len && str.getbyte(pos + 1) == 62
              pos += 2
              self_closing = true
              break
            else
              @pos = pos + 1
              record_error("expected '>'")
              return if @stopped
              break
            end
          end

          if !ws_seen && (v1_attrs || v1_ns || (pending_attrs && !pending_attrs.empty?) || (pending_ns && !pending_ns.empty?))
            @pos = pos
            record_error("attributes construct error")
            return if @stopped
          end

          # Inlined attribute name scan + 7-bit Fixnum packing!
          ans = pos
          akey1 = 1
          attr_colon = -1
          aascii = true
          while pos < len
            ab = str.getbyte(pos)
            break unless (ab >= 97 && ab <= 122) || (table[ab] & MASK_NAME_CHAR) != 0
            attr_colon = pos - ans if attr_colon < 0 && ab == 58
            if ab >= 128
              aascii = false
            elsif pos - ans < 8
              akey1 = (akey1 << 7) | ab
            end
            pos += 1
          end
          anl = pos - ans
          if anl == 0
            @pos = pos
            record_error("attributes construct error")
            return if @stopped
            gt = str.byteindex(">", pos)
            pos = gt ? gt + 1 : len
            break
          end

          attr_qname = if aascii && anl <= 8
            pool[akey1] || (pool[akey1] = -str.byteslice(ans, anl))
          else
            scan_name_long(str, ans, anl, akey1, aascii)
          end

          # Inline whitespace skip before '=' (fast-path single check: 99.9% is '=' directly!)
          if pos < len && str.getbyte(pos) != 61
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
            if pos >= len || str.getbyte(pos) != 61 # '='
              @pos = pos
              record_error("Specification mandates value for attribute #{attr_qname}")
              return if @stopped
              next
            end
          elsif pos >= len
            @pos = pos
            record_error("Specification mandates value for attribute #{attr_qname}")
            return if @stopped
            next
          end
          pos += 1
          if pos < len && str.getbyte(pos) <= 32
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
          end

          if pos >= len
            @pos = pos
            record_error("AttValue: \" or ' expected")
            return if @stopped
            break
          end

          quote = str.getbyte(pos)
          if quote == 34 || quote == 39 # '"' or "'"
            pos += 1
            vstart = pos
            has_special = false
            while pos < len
              vb = str.getbyte(pos)
              break if vb == quote
              if vb <= 38 && (vb == 38 || vb <= 13)
                has_special = true
              end
              pos += 1
            end
            if pos >= len
              @pos = len
              record_error("AttValue: #{quote == 34 ? '"' : "'"} expected")
              return if @stopped
              val = str.byteslice(vstart, len - vstart)
            else
              val = str.byteslice(vstart, pos - vstart)
              pos += 1
            end
            if has_special
              @pos = pos
              is_x = anl >= 5 && attr_qname.getbyte(0) == 120 && attr_qname.getbyte(1) == 109 &&
                attr_qname.getbyte(2) == 108 && attr_qname.getbyte(3) == 110 && attr_qname.getbyte(4) == 115 &&
                (anl == 5 || attr_qname.getbyte(5) == 58)
              val = normalize_attr_value_slow(val, is_x)
              return if @stopped
            end
          else
            @pos = pos
            record_error("AttValue: \" or ' expected")
            return if @stopped
            vstart = pos
            while pos < len
              vb = str.getbyte(pos)
              break if (table[vb] & MASK_WS) != 0 || vb == 62 || vb == 47
              pos += 1
            end
            @pos = pos
            is_x = anl >= 5 && attr_qname.getbyte(0) == 120 && attr_qname.getbyte(1) == 109 &&
              attr_qname.getbyte(2) == 108 && attr_qname.getbyte(3) == 110 && attr_qname.getbyte(4) == 115 &&
              (anl == 5 || attr_qname.getbyte(5) == 58)
            val = normalize_attr_value_slow(str.byteslice(vstart, pos - vstart), is_x)
            return if @stopped
          end

          if non_cdata_map && non_cdata_map[attr_qname]
            val = collapse_sax_spaces(val)
          end

          # Pure inlined byte check for xmlns / xmlns:prefix (0 String#start_with? calls!)
          if anl >= 5 && attr_qname.getbyte(0) == 120 && attr_qname.getbyte(1) == 109 &&
              attr_qname.getbyte(2) == 108 && attr_qname.getbyte(3) == 110 && attr_qname.getbyte(4) == 115 &&
              (anl == 5 || attr_qname.getbyte(5) == 58)
            if seen_xmlns && seen_xmlns[attr_qname]
              @pos = pos
              record_error("Attribute #{attr_qname} redefined")
              return if @stopped
            else
              (seen_xmlns ||= {})[attr_qname] = true
              if anl == 6 # "xmlns:" (malformed QName)
                record_ns_error("Failed to parse QName 'xmlns:'")
                if fast_v1
                  (v1_attrs ||= []) << [attr_qname, val]
                elsif @cb_start_ns
                  pending_attrs << attr_qname << val << -1
                end
              else
                ns_prefix = anl == 5 ? nil : -attr_qname.byteslice(6, anl - 6)
                if ns_prefix == "xml" && val != "http://www.w3.org/XML/1998/namespace"
                  record_ns_error("xml namespace prefix mapped to wrong URI")
                elsif ns_prefix == "xmlns"
                  record_ns_error("redefinition of the xmlns prefix is forbidden")
                elsif ns_prefix && val.empty?
                  record_ns_error("xmlns:#{ns_prefix}: Empty XML namespace is not allowed")
                else
                  if @cb_warning && !val.empty? && !val.byteindex(":")
                    @handler.warning("xmlns#{ns_prefix ? ":#{ns_prefix}" : ""}: URI #{val} is not absolute")
                  end
                  @ns_prefixes << ns_prefix
                  @ns_uris     << val
                  @ns_depths   << new_depth
                  @ns_top_depth = new_depth
                  if ns_prefix.nil?
                    @default_ns_uri = val.empty? ? nil : val
                  end
                  ns_pushed += 1
                  if fast_v1
                    (v1_ns ||= []) << [attr_qname, val]
                  elsif @cb_start_ns
                    pending_ns << ns_prefix << val
                  end
                end
              end
            end
          elsif fast_v1
            (v1_attrs ||= []) << [attr_qname, val]
          elsif @cb_start_ns
            pending_attrs << attr_qname << val << attr_colon
          end
        end

        @pos = pos

        # Apply DTD <!ATTLIST> default attributes & default xmlns / xmlns:* when present (nil on 99.9% of docs!)
        if @default_attrs && (def_list = @default_attrs[qname])
          di = 0
          dlen = def_list.length
          while di < dlen
            daname = def_list[di]
            daval  = def_list[di + 1]
            if daname == "xmlns" || daname.start_with?("xmlns:")
              if !(seen_xmlns && seen_xmlns[daname])
                (seen_xmlns ||= {})[daname] = true
                ns_prefix = daname.bytesize == 5 ? nil : -daname.byteslice(6, daname.bytesize - 6)
                @ns_prefixes << ns_prefix
                @ns_uris     << daval
                @ns_depths   << new_depth
                @ns_top_depth = new_depth
                if ns_prefix.nil?
                  @default_ns_uri = daval.empty? ? nil : daval
                end
                ns_pushed += 1
                if fast_v1
                  (v1_ns ||= []) << [daname, daval]
                elsif @cb_start_ns
                  pending_ns << ns_prefix << daval
                end
              end
              di += 2
              next
            end
            present = false
            if fast_v1
              if v1_attrs
                vi = 0
                while vi < v1_attrs.length
                  if v1_attrs[vi][0] == daname
                    present = true
                    break
                  end
                  vi += 1
                end
              end
              (v1_attrs ||= []) << [daname, daval] unless present
            elsif @cb_start_ns
              pi = 0
              while pi < pending_attrs.length
                if pending_attrs[pi] == daname
                  present = true
                  break
                end
                pi += 3
              end
              unless present
                dc = daname.byteindex(":") || -1
                pending_attrs << daname << daval << dc
              end
            end
            di += 2
          end
        end

        # Fast-path dispatch for handlers overriding start_element (NOT start_element_namespace)
        if fast_v1
          if v1_ns
            arr = v1_attrs ? (v1_ns + v1_attrs) : v1_ns
            @handler.start_element(qname, arr)
          elsif v1_attrs
            @handler.start_element(qname, v1_attrs)
          else
            @handler.start_element(qname, EMPTY_ARR)
          end

          if self_closing
            if @cb_end
              @handler.end_element(qname)
            end
            pop_namespaces(new_depth) if ns_pushed > 0
          else
            @qname_stack[@depth] = qname
            @depth = new_depth
          end
          return
        end

        dispatch_start_tag_ns(qname, qname_colon, pending_attrs, pending_ns, ns_pushed, self_closing, new_depth)
      end

      def dispatch_start_tag_ns(qname, qname_colon, pending_attrs, pending_ns, ns_pushed, self_closing, new_depth)
        if @cb_start_ns || @cb_end_ns
          if qname_colon >= 0
            if qname_colon == 0 || qname_colon + 1 >= qname.bytesize || qname.byteindex(":", qname_colon + 1)
              record_ns_error("Failed to parse QName '#{qname}'")
              elem_prefix = nil
              elem_local  = qname
              elem_uri    = nil
            else
              pair = @qname_split[qname]
              if pair
                elem_prefix = pair[0]
                elem_local  = pair[1]
              else
                elem_prefix = -qname.byteslice(0, qname_colon)
                elem_local  = -qname.byteslice(qname_colon + 1, qname.bytesize - qname_colon - 1)
                @qname_split[qname] = [elem_prefix, elem_local]
              end
              elem_uri = lookup_ns_uri(elem_prefix)
              if elem_uri.nil?
                record_ns_error("Namespace prefix #{elem_prefix} on #{elem_local} is not defined")
              end
            end
          else
            elem_prefix = nil
            elem_local  = qname
            elem_uri    = @default_ns_uri
          end
        else
          elem_prefix = nil
          elem_local  = qname
          elem_uri    = nil
        end

        if @cb_start_ns
          nlen = pending_ns.length
          ns_arr = if nlen == 0
            EMPTY_ARR
          else
            arr = Array.new(nlen >> 1)
            ni = 0
            ai = 0
            while ni < nlen
              arr[ai] = [pending_ns[ni], pending_ns[ni + 1]]
              ni += 2
              ai += 1
            end
            arr
          end

          alen = pending_attrs.length
          attr_arr = if alen == 0
            EMPTY_ARR
          else
            arr = Array.new(alen / 3)
            qsplit = @qname_split
            pi = 0
            ai = 0
            while pi < alen
              aq = pending_attrs[pi]
              av = pending_attrs[pi + 1]
              acolon = pending_attrs[pi + 2]
              if acolon >= 0
                if acolon == 0 || acolon + 1 >= aq.bytesize || aq.byteindex(":", acolon + 1)
                  record_ns_error("Failed to parse QName '#{aq}'")
                  arr[ai] = ATTR_STRUCT.new(aq, nil, nil, av)
                else
                  apair = qsplit[aq]
                  if apair
                    ap = apair[0]
                    al = apair[1]
                  else
                    ap = -aq.byteslice(0, acolon)
                    al = -aq.byteslice(acolon + 1, aq.bytesize - acolon - 1)
                    qsplit[aq] = [ap, al]
                  end
                  au = lookup_ns_uri(ap)
                  if au.nil?
                    record_ns_error("Namespace prefix #{ap} for #{al} on #{elem_local} is not defined")
                  end
                  arr[ai] = ATTR_STRUCT.new(al, ap, au, av)
                end
              else
                arr[ai] = ATTR_STRUCT.new(aq, nil, nil, av)
              end
              pi += 3
              ai += 1
            end
            # Check duplicate / colliding attributes (err_9) without bloating hot dispatch_start_tag_ns
            arr_len = arr.length
            if arr_len == 2
              if arr[0].localname.equal?(arr[1].localname)
                check_duplicate_ns_attrs(arr)
                return if @stopped
              end
            elsif arr_len > 2
              check_duplicate_ns_attrs(arr)
              return if @stopped
            end
            arr
          end

          @handler.start_element_namespace(elem_local, attr_arr, elem_prefix, elem_uri, ns_arr)
        end

        if self_closing
          if @cb_end_ns
            @handler.end_element_namespace(elem_local, elem_prefix, elem_uri)
          elsif @cb_end
            @handler.end_element(qname)
          end
          pop_namespaces(new_depth) if ns_pushed > 0
        else
          d = @depth
          @qname_stack[d] = qname
          if @cb_end_ns
            @local_stack[d]  = elem_local
            @prefix_stack[d] = elem_prefix
            @uri_stack[d]    = elem_uri
          end
          @depth = new_depth
        end
      end

      def check_duplicate_ns_attrs(arr)
        arr_len = arr.length
        i = 0
        while i < arr_len
          a1 = arr[i]
          l1 = a1.localname
          j = i + 1
          while j < arr_len
            a2 = arr[j]
            l2 = a2.localname
            if l1.equal?(l2) || l1 == l2
              u1 = a1.uri
              u2 = a2.uri
              if u1.nil? && u2.nil? && a1.prefix == a2.prefix
                record_error("Attribute #{l1} redefined")
                return
              elsif u1 && u1 == u2 && a1.prefix != a2.prefix
                record_ns_error("Namespaced Attribute #{l1} in '#{u1}' redefined")
              end
            end
            j += 1
          end
          i += 1
        end
      end

      def collapse_sax_spaces(val)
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

      def normalize_attr_value_slow(val, force_replace = false)
        return val if val.empty?

        if val.byteindex("\r") || val.byteindex("\n") || val.byteindex("\t")
          val.gsub!("\r\n", " ")
          val.tr!("\r\n\t", "   ")
        end

        if val.byteindex("&")
          val = decode_attr_entities(val, 0, force_replace || @replace_entities)
        end
        val
      end

      def decode_attr_entities(str, depth = 0, replace_entities = @replace_entities)
        len = str.bytesize
        amp = str.byteindex("&")
        return str unless amp

        out = +""
        pos = 0
        entities = @entities

        while amp
          out << str.byteslice(pos, amp - pos) if amp > pos
          semi = str.byteindex(";", amp + 1)
          if semi && semi > amp + 1
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && str.getbyte(ref_start) == 35 # '#'
              cp = XmlParser._parse_char_ref(str, ref_start + 1, semi)
              if cp && XmlParser._valid_xml_char?(cp)
                if cp == 38 && !replace_entities
                  out << "&#38;"
                else
                  out << cp.chr(Encoding::UTF_8)
                end
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              else
                record_error("Invalid charRef")
                return out if @stopped
              end
            elsif ref_len == 3 && str.getbyte(ref_start) == 97 && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112
              out << (replace_entities ? "&" : "&#38;")
              pos = semi + 1
              amp = str.byteindex("&", pos)
              next
            elsif ref_len == 2 && str.getbyte(ref_start + 1) == 116
              b0 = str.getbyte(ref_start)
              if b0 == 108
                out << "<"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              elsif b0 == 103
                out << ">"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            elsif ref_len == 4
              b0 = str.getbyte(ref_start)
              if b0 == 113 && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116
                out << '"'
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              elsif b0 == 97 && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115
                out << "'"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            end

            if ref_len > 0
              name = str.byteslice(ref_start, ref_len)
              if entities && (entry = entities[name])
                if !replace_entities
                  out << "&" << name << ";"
                elsif entry[0] == :internal
                  if depth >= 40
                    record_error("Maximum entity amplification factor exceeded")
                    return out
                  end
                  ev = entry[1]
                  @entity_exp_bytes += ev.bytesize
                  if @entity_exp_bytes > 500_000
                    record_error("Maximum entity amplification factor exceeded")
                    return out
                  end
                  expanded = ev.byteindex("&") ? decode_attr_entities(ev, depth + 1, true) : ev
                  return out if @stopped
                  out << expanded
                end
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              else
                if @has_external_dtd
                  @handler.warning("Entity '#{name}' not defined") if @cb_warning
                else
                  record_error("Entity '#{name}' not defined")
                  return out if @stopped
                end
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            else
              record_error("xmlParseEntityRef: no name")
              return out if @stopped
            end
          else
            record_error("xmlParseEntityRef: no name")
            return out if @stopped
          end

          out << "&"
          pos = amp + 1
          amp = str.byteindex("&", pos)
        end

        out << str.byteslice(pos, len - pos) if pos < len
        out
      end

      # --- End Tag (direct expected-length + '>' fast path: ZERO CHAR_CLASS lookups!) ---
      def parse_end_tag
        str = @str
        len = @len
        name_start = @pos

        if @depth > 0
          top_idx = @depth - 1
          expected = @qname_stack[top_idx]
          elen = expected.bytesize
          end_pos = name_start + elen
          if end_pos < len && str.getbyte(end_pos) == 62 # '>'
            match = true
            k = 0
            while k < elen
              if str.getbyte(name_start + k) != expected.getbyte(k)
                match = false
                break
              end
              k += 1
            end
            if match
              @pos = end_pos + 1
              if @cb_end_ns
                @handler.end_element_namespace(@local_stack[top_idx], @prefix_stack[top_idx], @uri_stack[top_idx])
              elsif @cb_end
                @handler.end_element(expected)
              end
              pop_namespaces(@depth) if @ns_top_depth == @depth
              @depth = top_idx
              return
            end
          end
        end

        parse_end_tag_slow(str, len, name_start)
      end

      def parse_end_tag_slow(str, len, name_start)
        table = CHAR_CLASS
        pos = name_start
        while pos < len && (table[str.getbyte(pos)] & MASK_NAME_CHAR) != 0
          pos += 1
        end
        name_len = pos - name_start

        while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end

        if pos < len && str.getbyte(pos) == 62 # '>'
          @pos = pos + 1
        else
          @pos = pos
          record_error("expected '>'")
          return if @stopped
        end

        if @depth == 0
          record_error("Extra content at the end of the document")
          return
        end

        top_idx = @depth - 1
        expected = @qname_stack[top_idx]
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
            if @cb_end_ns
              @handler.end_element_namespace(@local_stack[top_idx], @prefix_stack[top_idx], @uri_stack[top_idx])
            elsif @cb_end
              @handler.end_element(expected)
            end
            pop_namespaces(@depth) if @ns_top_depth == @depth
            @depth = top_idx
            return
          end
        end

        handle_mismatched_end_tag(str.byteslice(name_start, name_len), expected, top_idx)
      end

      def handle_mismatched_end_tag(closing_name, expected, top_idx)
        record_error("Opening and ending tag mismatch: #{expected} and #{closing_name}")
        return if @stopped

        idx = top_idx - 1
        while idx >= 0
          if @qname_stack[idx] == closing_name
            d = @depth
            while d > idx
              di = d - 1
              if @cb_end_ns
                @handler.end_element_namespace(@local_stack[di], @prefix_stack[di], @uri_stack[di])
              elsif @cb_end
                @handler.end_element(@qname_stack[di])
              end
              pop_namespaces(d) if @ns_top_depth == d
              d -= 1
            end
            @depth = idx
            return
          end
          idx -= 1
        end
      end

      # --- Zero-Extra-Alloc Entities in Text (decodes directly from @str[span_start...span_end]!) ---
      def emit_text_span_with_entities(span_start, span_end, has_cr)
        if has_cr
          raw = @str.byteslice(span_start, span_end - span_start)
          raw.gsub!("\r\n", "\n")
          raw.tr!("\r", "\n") if raw.byteindex("\r")
          emit_entities_from_buf(raw, 0, raw.bytesize)
        else
          emit_entities_from_buf(@str, span_start, span_end)
        end
      end

      def emit_entities_from_buf(str, pos, end_pos)
        entities = @entities
        buf = +""
        amp = str.byteindex("&", pos)

        while amp && amp < end_pos
          buf << str.byteslice(pos, amp - pos) if amp > pos

          semi = str.byteindex(";", amp + 1)
          if semi && semi < end_pos && semi > amp + 1
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && str.getbyte(ref_start) == 35 # '#'
              cp = XmlParser._parse_char_ref(str, ref_start + 1, semi)
              if cp && XmlParser._valid_xml_char?(cp)
                buf << cp.chr(Encoding::UTF_8)
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              else
                record_error("Invalid charRef")
                return if @stopped
              end
            elsif ref_len == 3 && str.getbyte(ref_start) == 97 && str.getbyte(ref_start + 1) == 109 && str.getbyte(ref_start + 2) == 112
              buf << "&"
              pos = semi + 1
              amp = str.byteindex("&", pos)
              next
            elsif ref_len == 2 && str.getbyte(ref_start + 1) == 116
              b0 = str.getbyte(ref_start)
              if b0 == 108 # 'lt'
                buf << "<"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              elsif b0 == 103 # 'gt'
                buf << ">"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            elsif ref_len == 4
              b0 = str.getbyte(ref_start)
              if b0 == 113 && str.getbyte(ref_start + 1) == 117 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 116
                buf << '"'
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              elsif b0 == 97 && str.getbyte(ref_start + 1) == 112 && str.getbyte(ref_start + 2) == 111 && str.getbyte(ref_start + 3) == 115
                buf << "'"
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            end

            if ref_len > 0
              name = str.byteslice(ref_start, ref_len)
              entry = entities ? entities[name] : nil
              if entry
                if entry[0] == :internal
                  val = entry[1]
                  @entity_exp_bytes += val.bytesize
                  if @entity_exp_bytes > 500_000 || @entity_exp_depth >= 40
                    record_error("Maximum entity amplification factor exceeded")
                    return
                  end
                  if val.byteindex("<")
                    if !buf.empty?
                      @handler.characters(buf) if @cb_chars
                      buf = +""
                    end
                    @handler.reference(name, val) if !@replace_entities && @cb_ref
                    parse_entity_markup(val)
                    return if @stopped
                  else
                    resolved = val.byteindex("&") ? decode_attr_entities(val, 0, true) : val
                    return if @stopped
                    if resolved.byteindex("\r")
                      resolved = resolved.gsub("\r\n", "\n")
                      resolved.tr!("\r", "\n")
                    end
                    if !@replace_entities
                      if !buf.empty?
                        @handler.characters(buf) if @cb_chars
                        buf = +""
                      end
                      @handler.reference(name, resolved) if @cb_ref
                      @handler.characters(resolved.dup) if @cb_chars && !resolved.empty?
                    else
                      buf << resolved
                    end
                  end
                else
                  if !buf.empty?
                    @handler.characters(buf) if @cb_chars
                    buf = +""
                  end
                  if @replace_entities
                    ext_text = resolve_external_entity(entry[1])
                    @handler.characters(ext_text) if @cb_chars && ext_text && !ext_text.empty?
                  else
                    @handler.reference(name, nil) if @cb_ref
                  end
                end
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              else
                if !buf.empty?
                  @handler.characters(buf) if @cb_chars
                  buf = +""
                end
                if @has_external_dtd
                  @handler.warning("Entity '#{name}' not defined") if @cb_warning
                else
                  record_error("Entity '#{name}' not defined")
                  return if @stopped
                end
                @handler.reference(name, nil) if !@replace_entities && @cb_ref
                pos = semi + 1
                amp = str.byteindex("&", pos)
                next
              end
            else
              record_error("xmlParseEntityRef: no name")
              return if @stopped
            end
          else
            record_error("xmlParseEntityRef: no name")
            return if @stopped
          end

          buf << "&"
          pos = amp + 1
          amp = str.byteindex("&", pos)
        end

        buf << str.byteslice(pos, end_pos - pos) if pos < end_pos
        @handler.characters(buf) if @cb_chars && !buf.empty?
      end

      def resolve_external_entity(sysid)
        return nil if sysid.nil? || sysid.empty?
        return nil if sysid.start_with?("http://", "https://", "ftp://")

        path = sysid.start_with?("file://") ? sysid.sub(/\Afile:\/\/+/, "/") : sysid
        unless File.file?(path)
          if @base_url && !@base_url.empty?
            candidate = File.expand_path(path, File.dirname(@base_url))
            path = candidate if File.file?(candidate)
          end
        end
        return nil unless File.file?(path)

        File.read(path, encoding: Encoding::UTF_8)
      rescue StandardError
        nil
      end

      # --- Comments, CDATA, PIs, DOCTYPE ---
      def parse_comment(close)
        str = @str
        start = @pos
        unless close
          record_error("Comment not terminated")
          return if @stopped
          content = str.byteslice(start, @len - start)
          @pos = @len
        else
          dh = str.byteindex("--", start)
          if dh && dh < close
            record_error("Double hyphen within comment")
            return if @stopped
          end
          content = @cb_comment ? str.byteslice(start, close - start) : nil
          @pos = close + 3
        end

        if @cb_comment && content
          if (close.nil? || @next_cr < close) && content.byteindex("\r")
            content.gsub!("\r\n", "\n")
            content.tr!("\r", "\n") if content.byteindex("\r")
          end
          @handler.comment(content)
        end
      end

      def parse_cdata(close)
        str = @str
        start = @pos
        unless close
          record_error("Sequence ']]>' not found")
          return if @stopped
          content = str.byteslice(start, @len - start)
          @pos = @len
        else
          content = @cb_cdata ? str.byteslice(start, close - start) : nil
          @pos = close + 3
        end

        if @cb_cdata && content
          if (close.nil? || @next_cr < close) && content.byteindex("\r")
            content.gsub!("\r\n", "\n")
            content.tr!("\r", "\n") if content.byteindex("\r")
          end
          @handler.cdata_block(content)
        end
      end

      def parse_pi(close)
        str = @str
        target = scan_name
        unless target
          record_error("ParsePI: PI target expected")
          return if @stopped
          @pos = close ? close + 2 : @len
          return
        end

        unless close
          record_error("ParsePI: PI #{target} never end ...")
          return if @stopped
          data = str.byteslice(@pos, @len - @pos).lstrip
          @pos = @len
        else
          dstart = @pos
          table = CHAR_CLASS
          while dstart < close && (table[str.getbyte(dstart)] & MASK_WS) != 0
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
          return
        end

        if @cb_pi
          if data && data.byteindex("\r")
            data = data.dup if data.frozen?
            data.gsub!("\r\n", "\n")
            data.tr!("\r", "\n") if data.byteindex("\r")
          end
          @handler.processing_instruction(target, data)
        end
      end

      def parse_doctype
        skip_ws
        name = scan_name
        unless name
          record_error("xmlParseDocTypeDecl : no DOCTYPE name !")
          return if @stopped
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        skip_ws
        if @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC"
          @has_external_dtd = true
          @pos += 6
          skip_ws
          scan_quoted_string
          skip_ws
          scan_quoted_string
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM"
          @has_external_dtd = true
          @pos += 6
          skip_ws
          scan_quoted_string
        end

        skip_ws
        if @pos < @len && @str.getbyte(@pos) == 91
          @pos += 1
          parse_internal_subset
        end

        skip_ws
        if @pos < @len && @str.getbyte(@pos) == 62
          @pos += 1
        else
          record_error("DOCTYPE improperly terminated")
        end
      end

      def parse_internal_subset
        str = @str
        len = @len
        while @pos < len
          skip_ws
          break if @pos >= len

          b = str.getbyte(@pos)
          if b == 93
            @pos += 1
            return
          elsif b == 60
            if @pos + 3 < len && str.byteslice(@pos, 4) == "<!--"
              @pos += 4
              cstart = @pos
              c = str.byteindex("-->", @pos)
              if c
                if @cb_comment
                  ctext = str.byteslice(cstart, c - cstart)
                  if ctext.byteindex("\r")
                    ctext = ctext.gsub("\r\n", "\n")
                    ctext.tr!("\r", "\n")
                  end
                  @handler.comment(ctext)
                end
                @pos = c + 3
              else
                @pos = len
              end
            elsif @pos + 2 < len && str.byteslice(@pos, 2) == "<?"
              @pos += 2
              c = str.byteindex("?>", @pos)
              @pos = c ? c + 2 : len
            elsif @pos + 9 < len && str.byteslice(@pos, 8) == "<!ENTITY" && (CHAR_CLASS[str.getbyte(@pos + 8)] & MASK_WS) != 0
              parse_entity_decl
            elsif @pos + 10 < len && str.byteslice(@pos, 9) == "<!ATTLIST" && (CHAR_CLASS[str.getbyte(@pos + 9)] & MASK_WS) != 0
              parse_attlist_decl
            else
              gt = str.byteindex(">", @pos)
              @pos = gt ? gt + 1 : len
            end
          elsif b == 37 # '%' top-level PE ref in internal subset
            @pos += 1
            pe_name = scan_name
            if pe_name && @pos < len && str.getbyte(@pos) == 59
              @pos += 1
              if @param_entities && (pe_val = @param_entities[pe_name]) && @entity_exp_depth < 40
                @entity_exp_depth += 1
                saved_str = @str
                saved_len = @len
                saved_pos = @pos
                begin
                  @str = pe_val
                  @len = pe_val.bytesize
                  @pos = 0
                  parse_internal_subset
                ensure
                  @str = saved_str
                  @len = saved_len
                  @pos = saved_pos
                  @entity_exp_depth -= 1
                end
              end
            else
              semi = str.byteindex(";", @pos)
              @pos = semi ? semi + 1 : @pos + 1
            end
          else
            @pos += 1
          end
        end
      end

      def parse_entity_decl
        @pos += 8
        skip_ws
        is_param = false
        if @pos < @len && @str.getbyte(@pos) == 37
          is_param = true
          @pos += 1
          skip_ws
        end
        name = scan_name
        skip_ws

        if name && is_param
          if @pos < @len && (@str.getbyte(@pos) == 34 || @str.getbyte(@pos) == 39)
            val = scan_quoted_string
            expanded = XmlParser._expand_entity_value_charrefs(val || "")
            (@param_entities ||= {})[name] ||= expanded
          end
        elsif name
          if @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM"
            @pos += 6
            skip_ws
            sysid = scan_quoted_string
            (@entities ||= {})[name] ||= [:external, sysid]
          elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC"
            @pos += 6
            skip_ws
            scan_quoted_string
            skip_ws
            sysid = scan_quoted_string
            (@entities ||= {})[name] ||= [:external, sysid]
          else
            val = scan_quoted_string
            expanded = XmlParser._expand_entity_value_charrefs(val || "")
            (@entities ||= {})[name] ||= [:internal, expanded]
          end
        end

        gt = @str.byteindex(">", @pos)
        @pos = gt ? gt + 1 : @len
      end

      def parse_attlist_decl
        @pos += 9
        skip_ws
        elem_name = scan_name
        return unless elem_name

        str = @str
        len = @len
        while @pos < len
          skip_ws
          break if @pos >= len
          if str.getbyte(@pos) == 62 # '>'
            @pos += 1
            return
          end

          attr_name = scan_name
          break unless attr_name
          skip_ws

          is_non_cdata = false
          if @pos < len && str.getbyte(@pos) == 40 # '('
            is_non_cdata = true
            rp = str.byteindex(")", @pos)
            @pos = rp ? rp + 1 : len
          else
            atype = scan_name
            is_non_cdata = (atype != "CDATA")
            skip_ws
            if atype == "NOTATION" && @pos < len && str.getbyte(@pos) == 40
              rp = str.byteindex(")", @pos)
              @pos = rp ? rp + 1 : len
            end
          end

          if is_non_cdata
            ((@attlist_non_cdata ||= {})[elem_name] ||= {})[attr_name] = true
          end

          skip_ws
          break if @pos >= len
          if str.getbyte(@pos) == 35 # '#' -> #REQUIRED, #IMPLIED, #FIXED "val"
            @pos += 1
            kw = scan_name
            skip_ws
            if kw == "FIXED"
              val = scan_quoted_string
              if val
                val = normalize_attr_value_slow(val, true)
                val = collapse_sax_spaces(val) if is_non_cdata
                list = ((@default_attrs ||= {})[elem_name] ||= [])
                list << attr_name << val
              end
            end
          elsif str.getbyte(@pos) == 34 || str.getbyte(@pos) == 39
            val = scan_quoted_string
            if val
              val = normalize_attr_value_slow(val, true)
              val = collapse_sax_spaces(val) if is_non_cdata
              list = ((@default_attrs ||= {})[elem_name] ||= [])
              list << attr_name << val
            end
          end
        end

        gt = @str.byteindex(">", @pos)
        @pos = gt ? gt + 1 : @len
      end

      def parse_entity_markup(markup)
        @entity_exp_depth += 1
        saved_str = @str
        saved_len = @len
        saved_pos = @pos
        saved_next_amp = @next_amp
        saved_next_cr  = @next_cr
        begin
          @str = markup
          @len = markup.bytesize
          @pos = 0
          @next_amp = markup.byteindex("&") || @len
          @next_cr  = markup.byteindex("\r") || @len
          while @pos < @len && !@stopped
            scan_loop_memory
          end
        ensure
          @str = saved_str
          @len = saved_len
          @pos = saved_pos
          @next_amp = saved_next_amp
          @next_cr  = saved_next_cr
          @entity_exp_depth -= 1
        end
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
          val = @str.byteslice(start, @len - start)
          @pos = @len
          return val
        end
        val = @str.byteslice(start, qend - start)
        @pos = qend + 1
        val
      end

      # --- Namespace Stack ---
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

      def pop_namespaces(depth)
        depths = @ns_depths
        prefixes = @ns_prefixes
        uris     = @ns_uris
        refreshed_default = false
        n = depths.length
        while n > 0 && depths[n - 1] == depth
          depths.pop
          pref = prefixes.pop
          uris.pop
          refreshed_default = true if pref.nil?
          n -= 1
        end
        @ns_top_depth = n > 0 ? depths[n - 1] : 0

        if refreshed_default
          @default_ns_uri = nil
          i = prefixes.length - 1
          while i >= 0
            if prefixes[i].nil?
              u = uris[i]
              @default_ns_uri = u.empty? ? nil : u
              break
            end
            i -= 1
          end
        end
      end

      # --- Error Handling ---
      def record_ns_error(message)
        msg = message.encoding == Encoding::UTF_8 ? message : message.encode(Encoding::UTF_8)
        @handler.error(msg) if @cb_error
      end

      def record_error(message)
        msg = message.encoding == Encoding::UTF_8 ? message : message.encode(Encoding::UTF_8)
        @handler.error(msg) if @cb_error

        unless @recovery
          @stopped = true
          if @push_mode
            sync_line_info
            col = @pos - @line_start
            col = 0 if col < 0
            err = XML::SyntaxError.new(msg, line: @line, column: col, level: 3)
            @fatal_error = err
            raise err
          end
        end
      end
    end
  end
end
