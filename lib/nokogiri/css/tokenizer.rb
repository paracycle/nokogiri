# frozen_string_literal: true

module Nokogiri
  module CSS
    # Byte-level CSS3/Selectors-4 tokenizer matching upstream Nokogiri::CSS::Tokenizer
    # token stream exactly with zero Regexp/StringScanner overhead.
    class Tokenizer # :nodoc:
      MASK_WS      = 1  # \s: 0x09..0x0D, 0x20
      MASK_DIGIT   = 2  # 0-9
      MASK_HEX     = 4  # 0-9A-Fa-f
      MASK_NMSTART = 8  # _A-Za-z or >= 0x80
      MASK_NMCHAR  = 16 # _A-Za-z0-9- or >= 0x80
      MASK_NL      = 32 # \n \r \f

      CHAR_TABLE = begin
        t = Array.new(256, 0)
        [9, 10, 11, 12, 13, 32].each { |b| t[b] |= MASK_WS }
        [10, 12, 13].each { |b| t[b] |= MASK_NL }
        (48..57).each { |b| t[b] |= MASK_DIGIT | MASK_HEX | MASK_NMCHAR }
        (65..70).each { |b| t[b] |= MASK_HEX | MASK_NMSTART | MASK_NMCHAR }
        (71..90).each { |b| t[b] |= MASK_NMSTART | MASK_NMCHAR }
        (97..102).each { |b| t[b] |= MASK_HEX | MASK_NMSTART | MASK_NMCHAR }
        (103..122).each { |b| t[b] |= MASK_NMSTART | MASK_NMCHAR }
        t[95] |= MASK_NMSTART | MASK_NMCHAR # '_'
        t[45] |= MASK_NMCHAR                # '-'
        (128..255).each { |b| t[b] |= MASK_NMSTART | MASK_NMCHAR }
        t.freeze
      end

      attr_reader :lineno
      attr_reader :filename
      attr_accessor :state

      def initialize
        @src = nil
        @pos = 0
        @len = 0
        @lineno = 1
        @filename = nil
        @state = nil
      end

      def scan_setup(str)
        @src = str
        @pos = 0
        @len = str.bytesize
        @lineno = 1
        @state = nil
      end

      def scan_str(str)
        scan_setup(str)
        do_parse
      end
      alias_method :scan, :scan_str

      def load_file(filename)
        @filename = filename
        File.open(filename, "r") do |f|
          scan_setup(f.read)
        end
      end

      def scan_file(filename)
        load_file(filename)
        do_parse
      end

      def next_token
        _next_token
      end

      def _next_token
        src = @src
        len = @len
        pos = @pos
        return nil if src.nil? || pos >= len

        tbl = CHAR_TABLE
        b = src.getbyte(pos)

        # 1. Leading whitespace: may belong to operator ({w}op{w}) or closing delimiter ({w}) / {w}]) or :S
        if (tbl[b] & MASK_WS) != 0
          ws_end = _skip_ws(src, pos + 1, len, tbl)
          if ws_end < len
            tok = _try_ws_operator(src, pos, ws_end, len, tbl)
            return tok if tok
          end
          @pos = ws_end
          return [:S, src.byteslice(pos, ws_end - pos)]
        end

        # 2. Check has({w} before general ident
        if b == 104 && pos + 3 < len &&
            src.getbyte(pos + 1) == 97 && src.getbyte(pos + 2) == 115 && src.getbyte(pos + 3) == 40 # "has("
          end_pos = _skip_ws(src, pos + 4, len, tbl)
          @pos = end_pos
          return [:HAS, src.byteslice(pos, end_pos - pos)]
        end

        # 3. Identifier or Function: -?{nmstart}{nmchar}* (and optional '(' {w})
        if (tbl[b] & MASK_NMSTART) != 0 || b == 92 # '\\'
          ident_end = _scan_ident_from_nmstart(src, pos, len, tbl)
          if ident_end > pos
            if ident_end < len && src.getbyte(ident_end) == 40 # '('
              end_pos = _skip_ws(src, ident_end + 1, len, tbl)
              @pos = end_pos
              return [:FUNCTION, src.byteslice(pos, end_pos - pos)]
            end
            @pos = ident_end
            return [:IDENT, src.byteslice(pos, ident_end - pos)]
          end
        elsif b == 45 # '-'
          if pos + 1 < len
            b1 = src.getbyte(pos + 1)
            if (tbl[b1] & MASK_NMSTART) != 0 || b1 == 92
              ident_end = _scan_ident_from_nmstart(src, pos + 1, len, tbl)
              if ident_end > pos + 1
                if ident_end < len && src.getbyte(ident_end) == 40 # '('
                  end_pos = _skip_ws(src, ident_end + 1, len, tbl)
                  @pos = end_pos
                  return [:FUNCTION, src.byteslice(pos, end_pos - pos)]
                end
                @pos = ident_end
                return [:IDENT, src.byteslice(pos, ident_end - pos)]
              end
            elsif (tbl[b1] & MASK_DIGIT) != 0 || (b1 == 46 && pos + 2 < len && (tbl[src.getbyte(pos + 2)] & MASK_DIGIT) != 0)
              num_end = _scan_number(src, pos, len, tbl)
              @pos = num_end
              return [:NUMBER, src.byteslice(pos, num_end - pos)]
            end
          end
        end

        # 4. HASH: #{nmchar}+
        if b == 35 # '#'
          hash_end = _scan_nmchars(src, pos + 1, len, tbl)
          if hash_end > pos + 1
            @pos = hash_end
            return [:HASH, src.byteslice(pos, hash_end - pos)]
          end
        end

        # 5. Operators without leading whitespace: ~= |= ^= $= *= != = ) ] + > , ~ // /
        tok = _try_ws_operator(src, pos, pos, len, tbl)
        return tok if tok

        # 6. LSQUARE: [{w}
        if b == 91 # '['
          end_pos = _skip_ws(src, pos + 1, len, tbl)
          @pos = end_pos
          return [:LSQUARE, src.byteslice(pos, end_pos - pos)]
        end

        # 7. :not({w}
        if b == 58 && pos + 4 < len &&
            src.getbyte(pos + 1) == 110 && src.getbyte(pos + 2) == 111 &&
            src.getbyte(pos + 3) == 116 && src.getbyte(pos + 4) == 40 # ":not("
          end_pos = _skip_ws(src, pos + 5, len, tbl)
          @pos = end_pos
          return [:NOT, src.byteslice(pos, end_pos - pos)]
        end

        # 8. NUMBER: [0-9]+ or [0-9]*\.[0-9]+
        if (tbl[b] & MASK_DIGIT) != 0 || (b == 46 && pos + 1 < len && (tbl[src.getbyte(pos + 1)] & MASK_DIGIT) != 0)
          num_end = _scan_number(src, pos, len, tbl)
          @pos = num_end
          return [:NUMBER, src.byteslice(pos, num_end - pos)]
        end

        # 9. STRING: "..." or '...'
        if b == 34 || b == 39 # '"' or "'"
          str_end = _scan_string(src, pos, len, b, tbl)
          if str_end > pos
            @pos = str_end
            return [:STRING, src.byteslice(pos, str_end - pos)]
          end
        end

        # 10. Single character fallback (.)
        char_len = _utf8_char_len(b, pos, len)
        ch = src.byteslice(pos, char_len)
        @pos = pos + char_len
        [ch, ch]
      end

      private

      def _skip_ws(src, pos, len, tbl)
        while pos < len && (tbl[src.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end
        pos
      end

      def _try_ws_operator(src, start, op_pos, len, tbl)
        b = src.getbyte(op_pos)
        case b
        when 126 # '~' -> ~= or ~
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:INCLUDES, src.byteslice(start, end_pos - start)]
          end
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:TILDE, src.byteslice(start, end_pos - start)]
        when 124 # '|' -> |= only (bare '|' is punctuation, NOT ws-consuming!)
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:DASHMATCH, src.byteslice(start, end_pos - start)]
          end
        when 94 # '^' -> ^=
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:PREFIXMATCH, src.byteslice(start, end_pos - start)]
          end
        when 36 # '$' -> $=
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:SUFFIXMATCH, src.byteslice(start, end_pos - start)]
          end
        when 42 # '*' -> *=
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:SUBSTRINGMATCH, src.byteslice(start, end_pos - start)]
          end
        when 33 # '!' -> !=
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 61
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:NOT_EQUAL, src.byteslice(start, end_pos - start)]
          end
        when 61 # '='
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:EQUAL, src.byteslice(start, end_pos - start)]
        when 41 # ')' -> {w}) (NO trailing whitespace!)
          end_pos = op_pos + 1
          @pos = end_pos
          return [:RPAREN, src.byteslice(start, end_pos - start)]
        when 93 # ']' -> {w}] (NO trailing whitespace!)
          end_pos = op_pos + 1
          @pos = end_pos
          return [:RSQUARE, src.byteslice(start, end_pos - start)]
        when 43 # '+'
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:PLUS, src.byteslice(start, end_pos - start)]
        when 62 # '>'
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:GREATER, src.byteslice(start, end_pos - start)]
        when 44 # ','
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:COMMA, src.byteslice(start, end_pos - start)]
        when 47 # '/' -> // or /
          if op_pos + 1 < len && src.getbyte(op_pos + 1) == 47
            end_pos = _skip_ws(src, op_pos + 2, len, tbl)
            @pos = end_pos
            return [:DOUBLESLASH, src.byteslice(start, end_pos - start)]
          end
          end_pos = _skip_ws(src, op_pos + 1, len, tbl)
          @pos = end_pos
          return [:SLASH, src.byteslice(start, end_pos - start)]
        end
        nil
      end

      def _scan_escape(src, pos, len, tbl)
        # pos is at '\\'
        return pos if pos + 1 >= len

        b1 = src.getbyte(pos + 1)
        if (tbl[b1] & MASK_HEX) != 0
          # unicode escape: \[0-9A-Fa-f]{1,6}(\r\n|[\s])?
          p = pos + 2
          max_p = pos + 7
          max_p = len if max_p > len
          while p < max_p && (tbl[src.getbyte(p)] & MASK_HEX) != 0
            p += 1
          end
          if p < len
            bw = src.getbyte(p)
            if bw == 13 && p + 1 < len && src.getbyte(p + 1) == 10
              p += 2
            elsif (tbl[bw] & MASK_WS) != 0
              p += 1
            end
          end
          return p
        elsif (tbl[b1] & MASK_NL) == 0
          # non-newline, non-hex escaped character
          return pos + 1 + _utf8_char_len(b1, pos + 1, len)
        end
        pos
      end

      def _scan_ident_from_nmstart(src, pos, len, tbl)
        b = src.getbyte(pos)
        if b == 92
          p = _scan_escape(src, pos, len, tbl)
          return pos if p == pos
        elsif (tbl[b] & MASK_NMSTART) != 0
          p = pos + 1
        else
          return pos
        end
        _scan_nmchars(src, p, len, tbl)
      end

      def _scan_nmchars(src, pos, len, tbl)
        while pos < len
          b = src.getbyte(pos)
          if (tbl[b] & MASK_NMCHAR) != 0
            pos += 1
          elsif b == 92
            next_p = _scan_escape(src, pos, len, tbl)
            break if next_p == pos
            pos = next_p
          else
            break
          end
        end
        pos
      end

      def _scan_number(src, pos, len, tbl)
        pos += 1 if pos < len && src.getbyte(pos) == 45 # '-'
        while pos < len && (tbl[src.getbyte(pos)] & MASK_DIGIT) != 0
          pos += 1
        end
        if pos + 1 < len && src.getbyte(pos) == 46 && (tbl[src.getbyte(pos + 1)] & MASK_DIGIT) != 0
          pos += 2
          while pos < len && (tbl[src.getbyte(pos)] & MASK_DIGIT) != 0
            pos += 1
          end
        end
        pos
      end

      def _scan_string(src, pos, len, quote, tbl)
        p = pos + 1
        while p < len
          b = src.getbyte(p)
          return p + 1 if b == quote

          if b == 92 # '\\'
            return pos if p + 1 >= len
            b1 = src.getbyte(p + 1)
            if b1 == 13 && p + 2 < len && src.getbyte(p + 2) == 10
              p += 3
            elsif (tbl[b1] & MASK_NL) != 0
              p += 2
            else
              next_p = _scan_escape(src, p, len, tbl)
              return pos if next_p == p
              p = next_p
            end
          elsif b == 13 && p + 1 < len && src.getbyte(p + 1) == 10
            p += 2
          else
            p += 1
          end
        end
        pos # unterminated string -> fall back to single-char quote token
      end

      def _utf8_char_len(b, pos, len)
        if b < 0x80
          1
        elsif (b & 0xE0) == 0xC0
          (pos + 2 <= len) ? 2 : 1
        elsif (b & 0xF0) == 0xE0
          (pos + 3 <= len) ? 3 : 1
        elsif (b & 0xF8) == 0xF0
          (pos + 4 <= len) ? 4 : 1
        else
          1
        end
      end
    end
  end
end
