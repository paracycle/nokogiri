# frozen_string_literal: true

module Nokogiri
  class EncodingHandler
    USEFUL_ALIASES = {
      "ISO-2022-JP" => "ISO-2022-JP",
      "NOKOGIRI-SENTINEL" => "ISO-2022-JP",
      "Windows-31J" => "CP932",
    }.freeze

    HTML_CHARSET_ALIASES = {
      "LATIN1" => Encoding::ISO_8859_1,
      "LATIN-1" => Encoding::ISO_8859_1,
      "L1" => Encoding::ISO_8859_1,
      "LATIN2" => Encoding::ISO_8859_2,
      "LATIN-2" => Encoding::ISO_8859_2,
      "ISO_8859-1" => Encoding::ISO_8859_1,
      "ISO_8859-1:1987" => Encoding::ISO_8859_1,
      "CP819" => Encoding::ISO_8859_1,
      "IBM819" => Encoding::ISO_8859_1,
      "UTF8" => Encoding::UTF_8,
      "X-SJIS" => Encoding::Shift_JIS,
    }.freeze

    @aliases = {}.freeze

    class << self
      def [](name)
        return nil if name.nil?

        key = name.to_s
        up = key.upcase
        aliases = @aliases
        if aliases.key?(up)
          return new(aliases[up])
        end

        enc = begin
          Encoding.find(key)
        rescue ArgumentError
          nil
        end
        enc ? new(enc.name) : nil
      end

      def alias(name, alias_name)
        updated = @aliases.dup
        updated[alias_name.to_s.upcase.freeze] = name.to_s.dup.freeze
        @aliases = updated.freeze
        nil
      end

      def delete(name)
        updated = @aliases.dup
        updated.delete(name.to_s.upcase)
        @aliases = updated.freeze
        nil
      end

      def clear_aliases!
        @aliases = {}.freeze
        nil
      end

      def install_default_aliases
        USEFUL_ALIASES.each do |alias_name, name|
          EncodingHandler.alias(name, alias_name) if EncodingHandler[alias_name].nil? || alias_name == "NOKOGIRI-SENTINEL"
        end
        nil
      end

      # Resolve an encoding name (accounting for registered aliases) to a Ruby Encoding object
      def resolve_encoding(name)
        return nil if name.nil? || name.empty?

        key = name.to_s
        up = key.upcase
        target = @aliases[up] || key
        Encoding.find(target)
      rescue ArgumentError
        HTML_CHARSET_ALIASES[up]
      end

      # Replace each invalid UTF-8 byte individually with U+FFFD (matching libxml2's
      # htmlValidateUtf8 / xmlGetUTF8Char per-byte replacement rather than Ruby's
      # maximal-subpart String#scrub). Only called when !str.valid_encoding?.
      def scrub_utf8_per_byte(str, scrubbed_offsets = nil)
        raw = str.b
        len = raw.bytesize
        out = String.new(capacity: len + 16, encoding: Encoding::UTF_8)
        i = 0
        run_start = 0
        while i < len
          b0 = raw.getbyte(i)
          if b0 < 0x80
            i += 1
            next
          end

          valid_len = 0
          if b0 >= 0xC2 && b0 <= 0xDF
            if i + 1 < len && (raw.getbyte(i + 1) & 0xC0) == 0x80
              valid_len = 2
            end
          elsif b0 == 0xE0
            if i + 2 < len
              b1 = raw.getbyte(i + 1)
              b2 = raw.getbyte(i + 2)
              valid_len = 3 if b1 >= 0xA0 && b1 <= 0xBF && (b2 & 0xC0) == 0x80
            end
          elsif (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF)
            if i + 2 < len && (raw.getbyte(i + 1) & 0xC0) == 0x80 && (raw.getbyte(i + 2) & 0xC0) == 0x80
              valid_len = 3
            end
          elsif b0 == 0xED
            if i + 2 < len
              b1 = raw.getbyte(i + 1)
              b2 = raw.getbyte(i + 2)
              valid_len = 3 if b1 >= 0x80 && b1 <= 0x9F && (b2 & 0xC0) == 0x80
            end
          elsif b0 == 0xF0
            if i + 3 < len
              b1 = raw.getbyte(i + 1)
              b2 = raw.getbyte(i + 2)
              b3 = raw.getbyte(i + 3)
              valid_len = 4 if b1 >= 0x90 && b1 <= 0xBF && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80
            end
          elsif b0 >= 0xF1 && b0 <= 0xF3
            if i + 3 < len && (raw.getbyte(i + 1) & 0xC0) == 0x80 &&
                (raw.getbyte(i + 2) & 0xC0) == 0x80 && (raw.getbyte(i + 3) & 0xC0) == 0x80
              valid_len = 4
            end
          elsif b0 == 0xF4
            if i + 3 < len
              b1 = raw.getbyte(i + 1)
              b2 = raw.getbyte(i + 2)
              b3 = raw.getbyte(i + 3)
              valid_len = 4 if b1 >= 0x80 && b1 <= 0x8F && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80
            end
          end

          if valid_len > 0
            i += valid_len
          else
            out << raw.byteslice(run_start, i - run_start).force_encoding(Encoding::UTF_8) if i > run_start
            scrubbed_offsets[out.bytesize] = true if scrubbed_offsets
            out << "\uFFFD"
            i += 1
            run_start = i
          end
        end
        out << raw.byteslice(run_start, len - run_start).force_encoding(Encoding::UTF_8) if run_start < len
        out
      end
    end

    attr_reader :name

    def initialize(name)
      @name = name
    end
  end
end

Nokogiri::EncodingHandler.install_default_aliases
