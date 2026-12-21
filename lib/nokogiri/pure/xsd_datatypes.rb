# frozen_string_literal: true

require "uri"

module Nokogiri
  module Pure
    # Shared W3C XML Schema (XSD 1.0) datatypes, facet validation, XSD regex
    # compilation, whitespace normalization, and safe local URI resolution.
    # Used by both Pure::XmlSchema and Pure::RelaxNG.
    module XsdDatatypes
      XSD_NS           = "http://www.w3.org/2001/XMLSchema"
      XSI_NS           = "http://www.w3.org/2001/XMLSchema-instance"
      XML_NS           = "http://www.w3.org/XML/1998/namespace"
      RELAXNG_NS       = "http://relaxng.org/ns/structure/1.0"
      XSD_DATATYPES_NS = "http://www.w3.org/2001/XMLSchema-datatypes"

      # XML 1.0 (Fifth Edition) NameStartChar / NameChar ranges
      NAME_START_CHAR_CLASS =
        ":A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF" \
        "\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F" \
        "\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD" \
        "\\u{10000}-\\u{EFFFF}"
      NAME_CHAR_EXTRA = "\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040"
      NAME_CHAR_CLASS = "#{NAME_START_CHAR_CLASS}#{NAME_CHAR_EXTRA}".freeze

      NCNAME_START_CHAR_CLASS =
        "A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF" \
        "\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F" \
        "\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD" \
        "\\u{10000}-\\u{EFFFF}"
      NCNAME_CHAR_CLASS = "#{NCNAME_START_CHAR_CLASS}#{NAME_CHAR_EXTRA}".freeze

      RE_NAME     = /\A[#{NAME_START_CHAR_CLASS}][#{NAME_CHAR_CLASS}]*\z/u
      RE_NCNAME   = /\A[#{NCNAME_START_CHAR_CLASS}][#{NCNAME_CHAR_CLASS}]*\z/u
      RE_NMTOKEN  = /\A[#{NAME_CHAR_CLASS}]+\z/u
      RE_QNAME    = /\A(?:[#{NCNAME_START_CHAR_CLASS}][#{NCNAME_CHAR_CLASS}]*:)?[#{NCNAME_START_CHAR_CLASS}][#{NCNAME_CHAR_CLASS}]*\z/u
      RE_LANGUAGE = /\A[a-zA-Z]{1,8}(?:-[a-zA-Z0-9]{1,8})*\z/
      RE_DECIMAL  = /\A([+-]?)(?:(\d+)(?:\.(\d*))?|\.(\d+))\z/
      RE_INTEGER  = /\A[+-]?\d+\z/
      RE_FLOAT    = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/
      RE_HEX      = /\A(?:[0-9a-fA-F]{2})*\z/

      RE_DATETIME = /\A(-?)(\d{4,})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_DATE     = /\A(-?)(\d{4,})-(\d{2})-(\d{2})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_TIME     = /\A(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_GYEAR    = /\A(-?)(\d{4,})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_GYM      = /\A(-?)(\d{4,})-(\d{2})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_GMONTH   = /\A--(\d{2})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_GMD      = /\A--(\d{2})-(\d{2})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_GDAY     = /\A---(\d{2})(Z|([+-])(\d{2}):(\d{2}))?\z/
      RE_DURATION = /\A(-?)P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?\z/

      DAYS_IN_MONTH = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze

      # Integer whitespace mode codes for zero-String-compare ZJIT dispatch
      WS_PRESERVE = 0
      WS_REPLACE  = 1
      WS_COLLAPSE = 2

      # Integer built-in datatype IDs for zero-String-compare ZJIT dispatch
      DT_UNKNOWN           = 0
      DT_ANY_SIMPLE        = 1
      DT_STRING            = 2
      DT_NORMALIZED_STRING = 3
      DT_TOKEN             = 4
      DT_LANGUAGE          = 5
      DT_NMTOKEN           = 6
      DT_NMTOKENS          = 7
      DT_NAME              = 8
      DT_NCNAME            = 9
      DT_ID                = 10
      DT_IDREF             = 11
      DT_IDREFS            = 12
      DT_ENTITY            = 13
      DT_ENTITIES          = 14
      DT_QNAME             = 15
      DT_NOTATION          = 16
      DT_ANY_URI           = 17
      DT_BOOLEAN           = 18
      DT_DECIMAL           = 19
      DT_INTEGER           = 20
      DT_NON_POSITIVE_INT  = 21
      DT_NEGATIVE_INT      = 22
      DT_NON_NEGATIVE_INT  = 23
      DT_POSITIVE_INT      = 24
      DT_LONG              = 25
      DT_INT               = 26
      DT_SHORT             = 27
      DT_BYTE              = 28
      DT_UNSIGNED_LONG     = 29
      DT_UNSIGNED_INT      = 30
      DT_UNSIGNED_SHORT    = 31
      DT_UNSIGNED_BYTE     = 32
      DT_FLOAT             = 33
      DT_DOUBLE            = 34
      DT_DATETIME          = 35
      DT_DATE              = 36
      DT_TIME              = 37
      DT_GYEAR             = 38
      DT_GYEAR_MONTH       = 39
      DT_GMONTH            = 40
      DT_GMONTH_DAY        = 41
      DT_GDAY              = 42
      DT_DURATION          = 43
      DT_HEX_BINARY        = 44
      DT_BASE64_BINARY     = 45

      BUILTIN_KIND_IDS = {
        "anySimpleType"      => DT_ANY_SIMPLE,
        "string"             => DT_STRING,
        "normalizedString"   => DT_NORMALIZED_STRING,
        "token"              => DT_TOKEN,
        "language"           => DT_LANGUAGE,
        "NMTOKEN"            => DT_NMTOKEN,
        "NMTOKENS"           => DT_NMTOKENS,
        "Name"               => DT_NAME,
        "NCName"             => DT_NCNAME,
        "ID"                 => DT_ID,
        "IDREF"              => DT_IDREF,
        "IDREFS"             => DT_IDREFS,
        "ENTITY"             => DT_ENTITY,
        "ENTITIES"           => DT_ENTITIES,
        "QName"              => DT_QNAME,
        "NOTATION"           => DT_NOTATION,
        "anyURI"             => DT_ANY_URI,
        "boolean"            => DT_BOOLEAN,
        "decimal"            => DT_DECIMAL,
        "integer"            => DT_INTEGER,
        "nonPositiveInteger" => DT_NON_POSITIVE_INT,
        "negativeInteger"    => DT_NEGATIVE_INT,
        "nonNegativeInteger" => DT_NON_NEGATIVE_INT,
        "positiveInteger"    => DT_POSITIVE_INT,
        "long"               => DT_LONG,
        "int"                => DT_INT,
        "short"              => DT_SHORT,
        "byte"               => DT_BYTE,
        "unsignedLong"       => DT_UNSIGNED_LONG,
        "unsignedInt"        => DT_UNSIGNED_INT,
        "unsignedShort"      => DT_UNSIGNED_SHORT,
        "unsignedByte"       => DT_UNSIGNED_BYTE,
        "float"              => DT_FLOAT,
        "double"             => DT_DOUBLE,
        "dateTime"           => DT_DATETIME,
        "date"               => DT_DATE,
        "time"               => DT_TIME,
        "gYear"              => DT_GYEAR,
        "gYearMonth"         => DT_GYEAR_MONTH,
        "gMonth"             => DT_GMONTH,
        "gMonthDay"          => DT_GMONTH_DAY,
        "gDay"               => DT_GDAY,
        "duration"           => DT_DURATION,
        "hexBinary"          => DT_HEX_BINARY,
        "base64Binary"       => DT_BASE64_BINARY,
      }.freeze

      # Integer subtype bounds: [min, max] (nil = unbounded)
      INTEGER_BOUNDS = {
        "integer"            => [nil, nil].freeze,
        "nonPositiveInteger" => [nil, 0].freeze,
        "negativeInteger"    => [nil, -1].freeze,
        "nonNegativeInteger" => [0, nil].freeze,
        "positiveInteger"    => [1, nil].freeze,
        "long"               => [-9_223_372_036_854_775_808, 9_223_372_036_854_775_807].freeze,
        "int"                => [-2_147_483_648, 2_147_483_647].freeze,
        "short"              => [-32_768, 32_767].freeze,
        "byte"               => [-128, 127].freeze,
        "unsignedLong"       => [0, 18_446_744_073_709_551_615].freeze,
        "unsignedInt"        => [0, 4_294_967_295].freeze,
        "unsignedShort"      => [0, 65_535].freeze,
        "unsignedByte"       => [0, 255].freeze,
      }.freeze

      # All built-in XSD 1.0 simple type names mapped to their default whiteSpace facet
      BUILTIN_WHITESPACE = {
        "anySimpleType"      => "preserve",
        "string"             => "preserve",
        "normalizedString"   => "replace",
        "token"              => "collapse",
        "language"           => "collapse",
        "NMTOKEN"            => "collapse",
        "NMTOKENS"           => "collapse",
        "Name"               => "collapse",
        "NCName"             => "collapse",
        "ID"                 => "collapse",
        "IDREF"              => "collapse",
        "IDREFS"             => "collapse",
        "ENTITY"             => "collapse",
        "ENTITIES"           => "collapse",
        "QName"              => "collapse",
        "NOTATION"           => "collapse",
        "anyURI"             => "collapse",
        "boolean"            => "collapse",
        "decimal"            => "collapse",
        "integer"            => "collapse",
        "nonPositiveInteger" => "collapse",
        "negativeInteger"    => "collapse",
        "nonNegativeInteger" => "collapse",
        "positiveInteger"    => "collapse",
        "long"               => "collapse",
        "int"                => "collapse",
        "short"              => "collapse",
        "byte"               => "collapse",
        "unsignedLong"       => "collapse",
        "unsignedInt"        => "collapse",
        "unsignedShort"      => "collapse",
        "unsignedByte"       => "collapse",
        "float"              => "collapse",
        "double"             => "collapse",
        "dateTime"           => "collapse",
        "date"               => "collapse",
        "time"               => "collapse",
        "gYear"              => "collapse",
        "gYearMonth"         => "collapse",
        "gMonth"             => "collapse",
        "gMonthDay"          => "collapse",
        "gDay"               => "collapse",
        "duration"           => "collapse",
        "hexBinary"          => "collapse",
        "base64Binary"       => "collapse",
      }.freeze

      # Common Unicode blocks referenced by \p{Is...} in XSD patterns
      UNICODE_BLOCKS = {
        "BasicLatin"                    => "\\u0000-\\u007F",
        "Latin-1Supplement"             => "\\u0080-\\u00FF",
        "LatinExtended-A"               => "\\u0100-\\u017F",
        "LatinExtended-B"               => "\\u0180-\\u024F",
        "IPAExtensions"                 => "\\u0250-\\u02AF",
        "SpacingModifierLetters"        => "\\u02B0-\\u02FF",
        "CombiningDiacriticalMarks"     => "\\u0300-\\u036F",
        "Greek"                         => "\\u0370-\\u03FF",
        "Cyrillic"                      => "\\u0400-\\u04FF",
        "Armenian"                      => "\\u0530-\\u058F",
        "Hebrew"                        => "\\u0590-\\u05FF",
        "Arabic"                        => "\\u0600-\\u06FF",
        "GeneralPunctuation"            => "\\u2000-\\u206F",
        "CurrencySymbols"               => "\\u20A0-\\u20CF",
        "LetterlikeSymbols"             => "\\u2100-\\u214F",
        "NumberForms"                   => "\\u2150-\\u218F",
        "Arrows"                        => "\\u2190-\\u21FF",
        "MathematicalOperators"         => "\\u2200-\\u22FF",
        "CJKUnifiedIdeographs"          => "\\u4E00-\\u9FFF",
        "Hiragana"                      => "\\u3040-\\u309F",
        "Katakana"                      => "\\u30A0-\\u30FF",
        "HangulSyllables"               => "\\uAC00-\\uD7AF",
        "PrivateUse"                    => "\\uE000-\\uF8FF",
      }.freeze

      # Comparable parsed temporal value for ordering facets
      class TemporalValue
        include Comparable

        attr_reader :kind, :epoch_seconds, :tz_specified

        def initialize(kind, epoch_seconds, tz_specified)
          @kind          = kind
          @epoch_seconds = epoch_seconds
          @tz_specified  = tz_specified
        end

        def <=>(other)
          return nil unless other.is_a?(TemporalValue) && @kind == other.kind

          @epoch_seconds <=> other.epoch_seconds
        end
      end

      # Comparable parsed duration value (months + seconds)
      class DurationValue
        include Comparable

        REFERENCE_DATES = [[1696, 9, 1].freeze, [1697, 2, 1].freeze, [1903, 3, 1].freeze, [1903, 7, 1].freeze].freeze

        attr_reader :months, :seconds

        def initialize(months, seconds)
          @months  = months
          @seconds = seconds
        end

        def <=>(other)
          return nil unless other.is_a?(DurationValue)

          order = nil
          REFERENCE_DATES.each do |reference|
            left = add_to_reference(@months, @seconds, reference)
            right = add_to_reference(other.months, other.seconds, reference)
            comparison = left <=> right
            return nil if order && comparison != order
            order = comparison
          end
          order
        end

        private

        def add_to_reference(months, seconds, reference)
          year, month, day = reference
          month_index = year * 12 + month - 1 + months
          target_year, month_index = month_index.divmod(12)
          target_month = month_index + 1
          target_day = [day, days_in_month(target_year, target_month)].min
          (days_from_civil(target_year, target_month, target_day) * 86_400) + seconds
        end

        def days_in_month(year, month)
          return 29 if month == 2 && (year % 4).zero? && (!(year % 100).zero? || (year % 400).zero?)
          return 28 if month == 2

          month == 4 || month == 6 || month == 9 || month == 11 ? 30 : 31
        end

        def days_from_civil(year, month, day)
          year -= 1 if month <= 2
          era = (year >= 0 ? year : year - 399).div(400)
          year_of_era = year - (era * 400)
          shifted_month = month + (month > 2 ? -3 : 9)
          day_of_year = ((153 * shifted_month + 2).div(5)) + day - 1
          day_of_era = (year_of_era * 365) + year_of_era.div(4) - year_of_era.div(100) + day_of_year
          (era * 146_097) + day_of_era
        end
      end

      # Result of parsing a lexical value against an XSD built-in datatype
      class ParsedValue
        attr_reader :valid, :normalized, :value, :length, :total_digits, :fraction_digits, :error

        def initialize(valid, normalized, value, length, total_digits, fraction_digits, error)
          @valid           = valid
          @normalized      = normalized
          @value           = value
          @length          = length
          @total_digits    = total_digits
          @fraction_digits = fraction_digits
          @error           = error
        end
      end

      class << self
        def builtin?(name)
          BUILTIN_WHITESPACE.key?(name)
        end

        def builtin_kind_id(name)
          BUILTIN_KIND_IDS[name] || DT_UNKNOWN
        end

        def ws_mode_id(ws)
          if ws == "preserve"
            WS_PRESERVE
          elsif ws == "replace"
            WS_REPLACE
          else
            WS_COLLAPSE
          end
        end

        def integer_kind?(kind_id)
          kind_id >= DT_INTEGER && kind_id <= DT_UNSIGNED_BYTE
        end

        def string_family_kind?(kind_id)
          kind_id >= DT_ANY_SIMPLE && kind_id <= DT_TOKEN
        end

        # Fast zero-allocation raw validators (handle leading/trailing XML whitespace
        # via index bounds without calling normalize_whitespace or allocating Strings).

        def valid_decimal_raw?(str)
          len = str.bytesize
          return false if len == 0

          i = 0
          e = len
          b = str.getbyte(0)
          if b <= 32
            while i < e
              b = str.getbyte(i)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              i += 1
            end
            return false if i == e
          end
          if str.getbyte(e - 1) <= 32
            while e > i
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
            return false if i == e
          end

          b = str.getbyte(i)
          i += 1 if b == 43 || b == 45
          return false if i == e

          digits = 0
          while i < e
            b = str.getbyte(i)
            if b >= 48 && b <= 57
              digits += 1
            elsif b == 46
              i += 1
              while i < e
                b = str.getbyte(i)
                return false unless b >= 48 && b <= 57

                digits += 1
                i += 1
              end
              return digits > 0
            else
              return false
            end
            i += 1
          end
          digits > 0
        end

        # Validate an integer string with pre-merged [min_bound, max_bound] and optional total_digits.
        # Returns true (valid), false (invalid), or nil (needs Bignum fallback).
        def valid_integer_raw?(str, min_bound, max_bound, total_digits)
          len = str.bytesize
          return false if len == 0

          i = 0
          e = len
          b = str.getbyte(0)
          if b <= 32
            while i < e
              b = str.getbyte(i)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              i += 1
            end
            return false if i == e
          end
          if str.getbyte(e - 1) <= 32
            while e > i
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
            return false if i == e
          end

          negative = false
          b = str.getbyte(i)
          if b == 43 || b == 45
            negative = (b == 45)
            i += 1
            return false if i == e
          end

          if min_bound.nil? && max_bound.nil? && total_digits.nil?
            while i < e
              b = str.getbyte(i)
              return false unless b >= 48 && b <= 57

              i += 1
            end
            return true
          end

          # Skip leading zeros for overflow-free Fixnum parsing and exact totalDigits count
          first_nz = i
          while first_nz < e && str.getbyte(first_nz) == 48
            first_nz += 1
          end
          if first_nz == e
            # All digits were '0' -> value is 0, significant_digits is 1
            return false if min_bound && 0 < min_bound
            return false if max_bound && 0 > max_bound
            return false if total_digits && 1 > total_digits

            return true
          end

          sig_len = e - first_nz
          return nil if sig_len > 18

          magnitude = 0
          j = first_nz
          while j < e
            b = str.getbyte(j)
            return false unless b >= 48 && b <= 57

            magnitude = magnitude * 10 + (b - 48)
            j += 1
          end

          value = negative ? -magnitude : magnitude
          return false if min_bound && value < min_bound
          return false if max_bound && value > max_bound
          return false if total_digits && sig_len > total_digits

          true
        end

        def valid_date_raw?(str)
          len = str.bytesize
          return false if len < 10

          s = 0
          e = len
          if str.getbyte(0) <= 32
            while s < e
              b = str.getbyte(s)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              s += 1
            end
          end
          if e > s && str.getbyte(e - 1) <= 32
            while e > s
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
          end
          slen = e - s
          return false if slen < 10

          # Fast path for standard 4-digit positive year: YYYY-MM-DD[tz]
          if str.getbyte(s + 4) == 45 && str.getbyte(s + 7) == 45
            y0 = str.getbyte(s) - 48
            y1 = str.getbyte(s + 1) - 48
            y2 = str.getbyte(s + 2) - 48
            y3 = str.getbyte(s + 3) - 48
            return false if y0 < 0 || y0 > 9 || y1 < 0 || y1 > 9 || y2 < 0 || y2 > 9 || y3 < 0 || y3 > 9

            year = ((y0 * 10 + y1) * 10 + y2) * 10 + y3
            return false if year == 0

            m0 = str.getbyte(s + 5) - 48
            m1 = str.getbyte(s + 6) - 48
            return false if m0 < 0 || m0 > 9 || m1 < 0 || m1 > 9

            month = m0 * 10 + m1
            return false if month < 1 || month > 12

            d0 = str.getbyte(s + 8) - 48
            d1 = str.getbyte(s + 9) - 48
            return false if d0 < 0 || d0 > 9 || d1 < 0 || d1 > 9

            day = d0 * 10 + d1
            return false if day < 1

            max_day = DAYS_IN_MONTH[month]
            if day > max_day
              return false unless month == 2 && day == 29 && (year & 3) == 0 && (year % 100 != 0 || year % 400 == 0)
            end

            pos = s + 10
            return true if pos == e

            return parse_timezone_lexical(str, pos, e) == e
          end

          valid_temporal_range?(DT_DATE, str, s, e)
        end

        def valid_datetime_raw?(str)
          len = str.bytesize
          return false if len < 19

          s = 0
          e = len
          if str.getbyte(0) <= 32
            while s < e
              b = str.getbyte(s)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              s += 1
            end
          end
          if e > s && str.getbyte(e - 1) <= 32
            while e > s
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
          end
          return false if e - s < 19

          valid_temporal_range?(DT_DATETIME, str, s, e)
        end

        def valid_time_raw?(str)
          len = str.bytesize
          return false if len < 8

          s = 0
          e = len
          if str.getbyte(0) <= 32
            while s < e
              b = str.getbyte(s)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              s += 1
            end
          end
          if e > s && str.getbyte(e - 1) <= 32
            while e > s
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
          end
          return false if e - s < 8

          pos = parse_time_lexical(str, s, e)
          return false if pos < 0
          return true if pos == e

          parse_timezone_lexical(str, pos, e) == e
        end

        def valid_temporal_range?(kind_id, str, s, e)
          pos = s
          pos += 1 if pos < e && str.getbyte(pos) == 45
          year_start = pos
          year_nonzero = false
          while pos < e && str.getbyte(pos) != 45
            b = str.getbyte(pos)
            return false unless b >= 48 && b <= 57

            year_nonzero = true if b != 48
            pos += 1
          end
          year_len = pos - year_start
          return false if year_len < 4 || !year_nonzero
          return false if year_len > 4 && str.getbyte(year_start) == 48
          return false if pos >= e || str.getbyte(pos) != 45

          pos += 1
          return false if pos + 5 > e

          month = two_digits_at(str, pos)
          return false if month < 1 || month > 12
          return false unless str.getbyte(pos + 2) == 45

          day = two_digits_at(str, pos + 3)
          return false if day < 1

          max_day = DAYS_IN_MONTH[month]
          if day > max_day
            return false unless month == 2 && day == 29

            # Only compute year mod 400 when checking Feb 29
            ym400 = 0
            yi = year_start
            yend = year_start + year_len
            while yi < yend
              ym400 = (ym400 * 10 + str.getbyte(yi) - 48) % 400
              yi += 1
            end
            return false unless (ym400 & 3) == 0 && (ym400 % 100 != 0 || ym400 == 0)
          end
          pos += 5

          if kind_id == DT_DATETIME
            return false if pos >= e || str.getbyte(pos) != 84

            pos += 1
            pos = parse_time_lexical(str, pos, e)
            return false if pos < 0
          end

          return true if pos == e

          parse_timezone_lexical(str, pos, e) == e
        end

        def valid_boolean_raw?(str)
          len = str.bytesize
          return false if len == 0

          s = 0
          e = len
          if str.getbyte(0) <= 32
            while s < e
              b = str.getbyte(s)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              s += 1
            end
            return false if s == e
          end
          if str.getbyte(e - 1) <= 32
            while e > s
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
          end

          slen = e - s
          if slen == 1
            b0 = str.getbyte(s)
            b0 == 48 || b0 == 49
          elsif slen == 4
            str.getbyte(s) == 116 && str.getbyte(s + 1) == 114 && str.getbyte(s + 2) == 117 && str.getbyte(s + 3) == 101
          elsif slen == 5
            str.getbyte(s) == 102 && str.getbyte(s + 1) == 97 && str.getbyte(s + 2) == 108 && str.getbyte(s + 3) == 115 && str.getbyte(s + 4) == 101
          else
            false
          end
        end

        def valid_float_raw?(str)
          len = str.bytesize
          return false if len == 0

          s = 0
          e = len
          if str.getbyte(0) <= 32
            while s < e
              b = str.getbyte(s)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              s += 1
            end
            return false if s == e
          end
          if str.getbyte(e - 1) <= 32
            while e > s
              b = str.getbyte(e - 1)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              e -= 1
            end
          end

          slen = e - s
          b0 = str.getbyte(s)
          if b0 == 73 && slen == 3
            return str.getbyte(s + 1) == 78 && str.getbyte(s + 2) == 70 # INF
          elsif b0 == 45 && slen == 4 && str.getbyte(s + 1) == 73
            return str.getbyte(s + 2) == 78 && str.getbyte(s + 3) == 70 # -INF
          elsif b0 == 78 && slen == 3
            return str.getbyte(s + 1) == 97 && str.getbyte(s + 2) == 78 # NaN
          end

          i = s
          i += 1 if b0 == 43 || b0 == 45
          digits = 0
          while i < e
            b = str.getbyte(i)
            break unless b >= 48 && b <= 57

            digits += 1
            i += 1
          end
          if i < e && str.getbyte(i) == 46
            i += 1
            while i < e
              b = str.getbyte(i)
              break unless b >= 48 && b <= 57

              digits += 1
              i += 1
            end
          end
          return false if digits == 0

          if i < e && (str.getbyte(i) == 69 || str.getbyte(i) == 101)
            i += 1
            if i < e && (str.getbyte(i) == 43 || str.getbyte(i) == 45)
              i += 1
            end
            exponent_digits = 0
            while i < e
              b = str.getbyte(i)
              break unless b >= 48 && b <= 57

              exponent_digits += 1
              i += 1
            end
            return false if exponent_digits == 0
          end
          i == e
        end

        def valid_builtin_by_kind?(kind_id, raw_str, ws_mode)
          str = normalize_whitespace_mode(raw_str, ws_mode)
          if kind_id == DT_NMTOKEN
            RE_NMTOKEN.match?(str)
          elsif kind_id == DT_NCNAME || kind_id == DT_ID || kind_id == DT_IDREF || kind_id == DT_ENTITY
            RE_NCNAME.match?(str)
          elsif kind_id == DT_ANY_URI
            valid_any_uri?(str)
          elsif kind_id == DT_LANGUAGE
            RE_LANGUAGE.match?(str)
          elsif kind_id == DT_NAME
            RE_NAME.match?(str)
          elsif kind_id == DT_HEX_BINARY
            RE_HEX.match?(str)
          else
            nil
          end
        end

        def normalize_whitespace_mode(str, mode)
          return str if mode == WS_PRESERVE

          len = str.bytesize
          return str if len == 0

          if mode == WS_REPLACE
            i = 0
            while i < len
              b = str.getbyte(i)
              if b == 9 || b == 10 || b == 13
                return str.tr("\t\n\r", "   ")
              end
              i += 1
            end
            str
          else
            first = str.getbyte(0)
            last  = str.getbyte(len - 1)
            needs_collapse = (first == 32 || first == 9 || first == 10 || first == 13 ||
                              last == 32 || last == 9 || last == 10 || last == 13)
            unless needs_collapse
              prev_sp = false
              i = 0
              while i < len
                b = str.getbyte(i)
                if b == 9 || b == 10 || b == 13
                  needs_collapse = true
                  break
                elsif b == 32
                  if prev_sp
                    needs_collapse = true
                    break
                  end
                  prev_sp = true
                else
                  prev_sp = false
                end
                i += 1
              end
            end
            return str unless needs_collapse

            s = str.tr("\t\n\r", "   ")
            s.strip!
            s.gsub!(/ {2,}/, " ")
            s
          end
        end

        # Validate common atomic built-ins without constructing ParsedValue or MatchData.
        # Returns nil for built-ins whose value-space needs the general parser.
        def valid_builtin_lexical?(type_name, raw_str, ws_override = nil)
          str = normalize_whitespace(raw_str, ws_override || BUILTIN_WHITESPACE[type_name] || "collapse")

          case type_name
          when "anySimpleType", "string", "normalizedString", "token"
            true
          when "language"
            RE_LANGUAGE.match?(str)
          when "NMTOKEN"
            RE_NMTOKEN.match?(str)
          when "Name"
            RE_NAME.match?(str)
          when "NCName", "ID", "IDREF", "ENTITY"
            RE_NCNAME.match?(str)
          when "anyURI"
            valid_any_uri?(str)
          when "boolean"
            str == "true" || str == "false" || str == "1" || str == "0"
          when "decimal"
            valid_decimal_lexical?(str)
          when "integer", "nonPositiveInteger", "negativeInteger", "nonNegativeInteger",
               "positiveInteger", "long", "int", "short", "byte",
               "unsignedLong", "unsignedInt", "unsignedShort", "unsignedByte"
            valid_integer_lexical?(type_name, str)
          when "float", "double"
            str == "INF" || str == "-INF" || str == "NaN" || valid_float_lexical?(str)
          when "dateTime", "date", "time"
            valid_temporal_lexical?(type_name, str)
          when "hexBinary"
            RE_HEX.match?(str)
          else
            nil
          end
        end

        def valid_decimal_lexical?(str)
          len = str.bytesize
          return false if len == 0

          i = 0
          b = str.getbyte(i)
          i += 1 if b == 43 || b == 45
          return false if i == len

          digits = 0
          while i < len
            b = str.getbyte(i)
            if b >= 48 && b <= 57
              digits += 1
            elsif b == 46
              break
            else
              return false
            end
            i += 1
          end

          if i < len
            i += 1
            while i < len
              b = str.getbyte(i)
              return false unless b >= 48 && b <= 57

              digits += 1
              i += 1
            end
          end
          digits > 0
        end

        def valid_integer_lexical?(type_name, str)
          len = str.bytesize
          return false if len == 0

          i = 0
          b = str.getbyte(0)
          i += 1 if b == 43 || b == 45
          return false if i == len

          while i < len
            b = str.getbyte(i)
            return false unless b >= 48 && b <= 57

            i += 1
          end

          bounds = INTEGER_BOUNDS[type_name]
          if bounds && (bounds[0] || bounds[1])
            value = str.to_i
            return false if bounds[0] && value < bounds[0]
            return false if bounds[1] && value > bounds[1]
          end
          true
        end

        def valid_string_facets?(type_name, raw_str, ws_override, facets)
          unless type_name == "string" || type_name == "anySimpleType" || type_name == "normalizedString" || type_name == "token"
            return nil
          end

          str = normalize_whitespace(raw_str, ws_override || "preserve")

          if (groups = facets[:pattern_groups])
            i = 0
            while i < groups.length
              group = groups[i]
              matched = false
              j = 0
              while j < group.length
                if group[j].match?(str)
                  matched = true
                  break
                end
                j += 1
              end
              return false unless matched

              i += 1
            end
          end

          if (patterns = facets[:patterns])
            i = 0
            while i < patterns.length
              return false unless patterns[i].match?(str)

              i += 1
            end
          end

          if (enumeration = facets[:enumeration])
            matched = false
            i = 0
            while i < enumeration.length
              entry = enumeration[i]
              if entry.is_a?(Array)
                if str == entry[0] || str == entry[1]
                  matched = true
                  break
                end
              elsif str == entry
                matched = true
                break
              end
              i += 1
            end
            return false unless matched
          end

          len = str.length
          exact = facets[:length]
          min_len = facets[:minLength]
          max_len = facets[:maxLength]
          return false if exact && len != exact
          return false if min_len && len < min_len
          return false if max_len && len > max_len

          min_inclusive = facets[:minInclusive]
          max_inclusive = facets[:maxInclusive]
          min_exclusive = facets[:minExclusive]
          max_exclusive = facets[:maxExclusive]
          return nil if (min_inclusive && !min_inclusive.is_a?(String)) ||
                        (max_inclusive && !max_inclusive.is_a?(String)) ||
                        (min_exclusive && !min_exclusive.is_a?(String)) ||
                        (max_exclusive && !max_exclusive.is_a?(String))

          if min_inclusive && str < min_inclusive
            return false
          end
          if max_inclusive && str > max_inclusive
            return false
          end
          if min_exclusive && str <= min_exclusive
            return false
          end
          if max_exclusive && str >= max_exclusive
            return false
          end

          true
        end

        def valid_integer_facets?(type_name, raw_str, ws_override, facets)
          return nil unless facets
          return nil if facets[:enumeration] || facets[:pattern_groups] || facets[:patterns]

          min_inclusive = facets[:minInclusive]
          max_inclusive = facets[:maxInclusive]
          min_exclusive = facets[:minExclusive]
          max_exclusive = facets[:maxExclusive]
          total_digits = facets[:totalDigits]
          fraction_digits = facets[:fractionDigits]
          return nil unless min_inclusive || max_inclusive || min_exclusive || max_exclusive || total_digits || fraction_digits

          str = normalize_whitespace(raw_str, ws_override || "collapse")
          len = str.bytesize
          return false if len == 0

          i = 0
          negative = false
          b = str.getbyte(i)
          if b == 43 || b == 45
            negative = b == 45
            i += 1
          end
          return false if i == len

          magnitude = 0
          significant_digits = 0
          leading_zero = true
          while i < len
            b = str.getbyte(i)
            return false unless b >= 48 && b <= 57

            digit = b - 48
            if digit != 0 || !leading_zero
              leading_zero = false
              significant_digits += 1
            end
            return nil if magnitude > (1_000_000_000_000_000_000 - digit) / 10

            magnitude = magnitude * 10 + digit
            i += 1
          end
          significant_digits = 1 if significant_digits == 0
          value = negative ? -magnitude : magnitude

          bounds = INTEGER_BOUNDS[type_name]
          return nil unless bounds
          return false if bounds[0] && value < bounds[0]
          return false if bounds[1] && value > bounds[1]
          return false if min_inclusive && (!min_inclusive.is_a?(Integer) || value < min_inclusive)
          return false if max_inclusive && (!max_inclusive.is_a?(Integer) || value > max_inclusive)
          return false if min_exclusive && (!min_exclusive.is_a?(Integer) || value <= min_exclusive)
          return false if max_exclusive && (!max_exclusive.is_a?(Integer) || value >= max_exclusive)
          return false if total_digits && significant_digits > total_digits
          return false if fraction_digits && fraction_digits < 0

          true
        end

        def valid_float_lexical?(str)
          len = str.bytesize
          return false if len == 0

          i = 0
          b = str.getbyte(i)
          i += 1 if b == 43 || b == 45
          digits = 0
          while i < len
            b = str.getbyte(i)
            break unless b >= 48 && b <= 57

            digits += 1
            i += 1
          end
          if i < len && str.getbyte(i) == 46
            i += 1
            while i < len
              b = str.getbyte(i)
              break unless b >= 48 && b <= 57

              digits += 1
              i += 1
            end
          end
          return false if digits == 0

          if i < len && (str.getbyte(i) == 69 || str.getbyte(i) == 101)
            i += 1
            if i < len && (str.getbyte(i) == 43 || str.getbyte(i) == 45)
              i += 1
            end
            exponent_digits = 0
            while i < len
              b = str.getbyte(i)
              break unless b >= 48 && b <= 57

              exponent_digits += 1
              i += 1
            end
            return false if exponent_digits == 0
          end
          i == len
        end

        def valid_temporal_lexical?(type_name, str)
          len = str.bytesize
          return false if len < 8

          if type_name == "time"
            pos = parse_time_lexical(str, 0, len)
            return false if pos < 0

            return parse_timezone_lexical(str, pos, len) == len
          end

          pos = 0
          pos += 1 if str.getbyte(pos) == 45
          year_start = pos
          year_mod_400 = 0
          year_nonzero = false
          while pos < len && str.getbyte(pos) != 45
            b = str.getbyte(pos)
            return false unless b >= 48 && b <= 57

            year_nonzero = true if b != 48
            year_mod_400 = (year_mod_400 * 10 + b - 48) % 400
            pos += 1
          end
          year_len = pos - year_start
          return false if year_len < 4 || !year_nonzero
          return false if year_len > 4 && str.getbyte(year_start) == 48
          return false if pos >= len || str.getbyte(pos) != 45

          pos += 1
          return false if pos + 4 >= len
          month = two_digits_at(str, pos)
          return false if month < 1 || month > 12
          return false unless str.getbyte(pos + 2) == 45

          day = two_digits_at(str, pos + 3)
          return false if day < 1
          max_day = DAYS_IN_MONTH[month]
          if month == 2 && (year_mod_400 % 4 == 0 && (year_mod_400 % 100 != 0 || year_mod_400 == 0))
            max_day = 29
          end
          return false if day > max_day
          pos += 5

          if type_name == "dateTime"
            return false if pos >= len || str.getbyte(pos) != 84

            pos += 1
            pos = parse_time_lexical(str, pos, len)
            return false if pos < 0
          end

          timezone_end = parse_timezone_lexical(str, pos, len)
          timezone_end == len
        end

        def two_digits_at(str, pos)
          a = str.getbyte(pos)
          b = str.getbyte(pos + 1)
          return -1 unless a >= 48 && a <= 57 && b >= 48 && b <= 57

          (a - 48) * 10 + b - 48
        end

        def parse_time_lexical(str, pos, len)
          return -1 if pos + 8 > len
          return -1 unless str.getbyte(pos + 2) == 58 && str.getbyte(pos + 5) == 58

          hour = two_digits_at(str, pos)
          minute = two_digits_at(str, pos + 3)
          second = two_digits_at(str, pos + 6)
          return -1 if hour < 0 || minute < 0 || second < 0
          return -1 if minute > 59 || second > 59

          pos += 8
          fraction_nonzero = false
          if pos < len && str.getbyte(pos) == 46
            pos += 1
            fraction_start = pos
            while pos < len
              b = str.getbyte(pos)
              break unless b >= 48 && b <= 57

              fraction_nonzero = true if b != 48
              pos += 1
            end
            return -1 if pos == fraction_start
          end
          return -1 if hour > 24
          return -1 if hour == 24 && (minute != 0 || second != 0 || fraction_nonzero)

          pos
        end

        def parse_timezone_lexical(str, pos, len)
          return pos if pos == len
          return pos + 1 if str.getbyte(pos) == 90 && pos + 1 == len
          return -1 unless str.getbyte(pos) == 43 || str.getbyte(pos) == 45
          return -1 unless pos + 6 == len
          return -1 unless str.getbyte(pos + 3) == 58

          hour = two_digits_at(str, pos + 1)
          minute = two_digits_at(str, pos + 4)
          return -1 if hour < 0 || minute < 0 || hour > 14 || minute > 59 || (hour == 14 && minute != 0)

          pos + 6
        end

        def default_whitespace(type_name)
          BUILTIN_WHITESPACE[type_name] || "collapse"
        end

        # Fast, allocation-light XML whitespace normalization
        def normalize_whitespace(str, mode)
          return str if mode == "preserve" || mode.nil?

          len = str.bytesize
          return str if len == 0

          if mode == "replace"
            i = 0
            while i < len
              b = str.getbyte(i)
              if b == 9 || b == 10 || b == 13
                return str.tr("\t\n\r", "   ")
              end
              i += 1
            end
            str
          else
            # "collapse": fast scan checks if string is already collapsed (zero allocs!)
            first = str.getbyte(0)
            last  = str.getbyte(len - 1)
            needs_collapse = (first == 32 || first == 9 || first == 10 || first == 13 ||
                              last == 32 || last == 9 || last == 10 || last == 13)
            unless needs_collapse
              prev_sp = false
              i = 0
              while i < len
                b = str.getbyte(i)
                if b == 9 || b == 10 || b == 13
                  needs_collapse = true
                  break
                elsif b == 32
                  if prev_sp
                    needs_collapse = true
                    break
                  end
                  prev_sp = true
                else
                  prev_sp = false
                end
                i += 1
              end
            end
            return str unless needs_collapse

            s = str.tr("\t\n\r", "   ")
            s.strip!
            s.gsub!(/ {2,}/, " ")
            s
          end
        end

        # Validate & parse a string against a built-in XSD 1.0 datatype name.
        # Returns a ParsedValue.
        def parse_builtin(type_name, raw_str, ws_override = nil, ns_resolver = nil)
          ws = ws_override || BUILTIN_WHITESPACE[type_name] || "collapse"
          str = normalize_whitespace(raw_str, ws)

          case type_name
          when "anySimpleType", "string", "normalizedString", "token"
            ParsedValue.new(true, str, str, str.length, nil, nil, nil)
          when "language"
            if RE_LANGUAGE.match?(str)
              ParsedValue.new(true, str, str, str.length, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:language'")
            end
          when "NMTOKEN"
            if RE_NMTOKEN.match?(str)
              ParsedValue.new(true, str, str, str.length, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:NMTOKEN'")
            end
          when "NMTOKENS"
            items = str.empty? ? [] : str.split(" ")
            if items.empty? || !items.all? { |it| RE_NMTOKEN.match?(it) }
              invalid(str, "'#{str}' is not a valid value of the list type 'xs:NMTOKENS'")
            else
              ParsedValue.new(true, str, items, items.length, nil, nil, nil)
            end
          when "Name"
            if RE_NAME.match?(str)
              ParsedValue.new(true, str, str, str.length, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:Name'")
            end
          when "NCName", "ID", "IDREF", "ENTITY"
            if RE_NCNAME.match?(str)
              ParsedValue.new(true, str, str, str.length, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:#{type_name}'")
            end
          when "IDREFS", "ENTITIES"
            items = str.empty? ? [] : str.split(" ")
            if items.empty? || !items.all? { |it| RE_NCNAME.match?(it) }
              invalid(str, "'#{str}' is not a valid value of the list type 'xs:#{type_name}'")
            else
              ParsedValue.new(true, str, items, items.length, nil, nil, nil)
            end
          when "QName", "NOTATION"
            if RE_QNAME.match?(str)
              if (colon = str.byteindex(":"))
                prefix = str.byteslice(0, colon)
                local  = str.byteslice(colon + 1, str.bytesize - colon - 1)
                if ns_resolver
                  uri = ns_resolver.call(prefix)
                  if uri.nil?
                    return invalid(str, "'#{str}' has undeclared namespace prefix '#{prefix}'")
                  end
                  ParsedValue.new(true, str, [uri, local], str.length, nil, nil, nil)
                else
                  ParsedValue.new(true, str, str, str.length, nil, nil, nil)
                end
              else
                if ns_resolver
                  uri = ns_resolver.call(nil)
                  ParsedValue.new(true, str, [uri, str], str.length, nil, nil, nil)
                else
                  ParsedValue.new(true, str, str, str.length, nil, nil, nil)
                end
              end
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:#{type_name}'")
            end
          when "anyURI"
            if valid_any_uri?(str)
              ParsedValue.new(true, str, str, str.length, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:anyURI'")
            end
          when "boolean"
            case str
            when "true", "1"
              ParsedValue.new(true, str, true, nil, nil, nil, nil)
            when "false", "0"
              ParsedValue.new(true, str, false, nil, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:boolean'")
            end
          when "decimal"
            parse_decimal(str)
          when "integer", "nonPositiveInteger", "negativeInteger", "nonNegativeInteger",
               "positiveInteger", "long", "int", "short", "byte",
               "unsignedLong", "unsignedInt", "unsignedShort", "unsignedByte"
            parse_integer(type_name, str)
          when "float", "double"
            parse_float(type_name, str)
          when "dateTime"
            parse_datetime(str)
          when "date"
            parse_date(str)
          when "time"
            parse_time(str)
          when "gYear"
            parse_gyear(str)
          when "gYearMonth"
            parse_gyear_month(str)
          when "gMonth"
            parse_gmonth(str)
          when "gMonthDay"
            parse_gmonth_day(str)
          when "gDay"
            parse_gday(str)
          when "duration"
            parse_duration(str)
          when "hexBinary"
            if RE_HEX.match?(str)
              ParsedValue.new(true, str, str.upcase, str.bytesize / 2, nil, nil, nil)
            else
              invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:hexBinary'")
            end
          when "base64Binary"
            parse_base64(str)
          else
            invalid(str, "Unknown built-in XSD datatype '#{type_name}'")
          end
        end

        # Validate facets hash against an already-parsed ParsedValue.
        # Facets keys:
        #   :length, :minLength, :maxLength (Integer)
        #   :minInclusive, :maxInclusive, :minExclusive, :maxExclusive (parsed comparable values or raw strings)
        #   :totalDigits, :fractionDigits (Integer)
        #   :enumeration (Array of [raw, parsed_value])
        #   :pattern_groups (Array of Array<Regexp> — AND of OR groups)
        # Returns nil on success, or an error String.
        def check_facets(parsed, facets, base_type_name = nil)
          return nil if facets.nil? || facets.empty?

          # Pattern groups: each group is an Array of Regexps (OR within group, AND across groups)
          if (pgroups = facets[:pattern_groups])
            i = 0
            glen = pgroups.length
            while i < glen
              group = pgroups[i]
              matched = false
              j = 0
              jlen = group.length
              while j < jlen
                if group[j].match?(parsed.normalized)
                  matched = true
                  break
                end
                j += 1
              end
              unless matched
                return "The value '#{parsed.normalized}' is not accepted by the pattern facet"
              end
              i += 1
            end
          end

          # Single pattern shortcut (used by RelaxNG data params)
          if (pats = facets[:patterns])
            i = 0
            len = pats.length
            while i < len
              unless pats[i].match?(parsed.normalized)
                return "The value '#{parsed.normalized}' is not accepted by the pattern facet"
              end
              i += 1
            end
          end

          # Enumeration
          if (enums = facets[:enumeration])
            val = parsed.value
            norm = parsed.normalized
            matched = false
            i = 0
            len = enums.length
            while i < len
              entry = enums[i]
              if entry.is_a?(Array)
                ev = entry[1]
                if values_equal?(val, ev) || norm == entry[0]
                  matched = true
                  break
                end
              elsif values_equal?(val, entry) || norm == entry
                matched = true
                break
              end
              i += 1
            end
            unless matched
              return "The value '#{parsed.normalized}' is not an element of the set of allowed enumeration values"
            end
          end

          # Length facets
          if (len_val = parsed.length)
            if (exact = facets[:length]) && len_val != exact
              return "The value '#{parsed.normalized}' has length #{len_val}, expected #{exact}"
            end
            if (min_l = facets[:minLength]) && len_val < min_l
              return "The value '#{parsed.normalized}' has length #{len_val}, less than minLength #{min_l}"
            end
            if (max_l = facets[:maxLength]) && len_val > max_l
              return "The value '#{parsed.normalized}' has length #{len_val}, greater than maxLength #{max_l}"
            end
          end

          # Digit facets
          if (td = facets[:totalDigits]) && parsed.total_digits && parsed.total_digits > td
            return "The value '#{parsed.normalized}' has #{parsed.total_digits} total digits, exceeding totalDigits #{td}"
          end
          if (fd = facets[:fractionDigits]) && parsed.fraction_digits && parsed.fraction_digits > fd
            return "The value '#{parsed.normalized}' has #{parsed.fraction_digits} fraction digits, exceeding fractionDigits #{fd}"
          end

          # Range facets (value-space comparison)
          val = parsed.value
          if facets[:minInclusive] || facets[:maxInclusive] || facets[:minExclusive] || facets[:maxExclusive]
            return "NaN is not comparable with range facets" if val.is_a?(Float) && val.nan?

            if (bound = facets[:minInclusive])
              cmp = compare_values(val, resolve_bound(bound, base_type_name))
              return "The value '#{parsed.normalized}' is less than minInclusive '#{bound}'" if cmp.nil? || cmp < 0
            end
            if (bound = facets[:maxInclusive])
              cmp = compare_values(val, resolve_bound(bound, base_type_name))
              return "The value '#{parsed.normalized}' is greater than maxInclusive '#{bound}'" if cmp.nil? || cmp > 0
            end
            if (bound = facets[:minExclusive])
              cmp = compare_values(val, resolve_bound(bound, base_type_name))
              return "The value '#{parsed.normalized}' is not greater than minExclusive '#{bound}'" if cmp.nil? || cmp <= 0
            end
            if (bound = facets[:maxExclusive])
              cmp = compare_values(val, resolve_bound(bound, base_type_name))
              return "The value '#{parsed.normalized}' is not less than maxExclusive '#{bound}'" if cmp.nil? || cmp >= 0
            end
          end

          nil
        end

        def values_equal?(a, b)
          return false if a.is_a?(Float) && a.nan?
          return false if b.is_a?(Float) && b.nan?

          if a.is_a?(Numeric) && b.is_a?(Numeric)
            a == b
          elsif a.is_a?(TemporalValue) && b.is_a?(TemporalValue)
            (a <=> b) == 0
          elsif a.is_a?(DurationValue) && b.is_a?(DurationValue)
            (a <=> b) == 0
          else
            a == b
          end
        end

        def compare_values(a, b)
          return nil if b.nil?
          return nil if (a.is_a?(Float) && a.nan?) || (b.is_a?(Float) && b.nan?)

          a <=> b
        end

        # Compile a simple fixed-length ASCII byte-range XSD pattern into [lo_bytes, hi_bytes]
        # for zero-C-call fast-path matching. Returns nil for any pattern with alternation,
        # variable quantifiers, groups, negated classes, or non-ASCII constructs (caller falls
        # back to the full Onigmo Regexp, and also falls back on any fast-path mismatch so
        # Unicode \p{Nd} digits continue to match identically to W3C XSD 1.0).
        def compile_ascii_pattern(pat)
          return nil if pat.nil? || pat.empty? || !pat.ascii_only?

          los = []
          his = []
          i = 0
          len = pat.bytesize
          while i < len
            b = pat.getbyte(i)
            if b == 92 # '\'
              return nil if i + 1 >= len

              nxt = pat.getbyte(i + 1)
              if nxt == 100 # \d
                lo = 48
                hi = 57
                i += 2
              elsif nxt == 45 || nxt == 46 || nxt == 47 || nxt == 95 || nxt == 58 ||
                    nxt == 43 || nxt == 42 || nxt == 63 || nxt == 40 || nxt == 41 ||
                    nxt == 91 || nxt == 93 || nxt == 123 || nxt == 125 || nxt == 92 ||
                    nxt == 94 || nxt == 36 || nxt == 124
                lo = nxt
                hi = nxt
                i += 2
              else
                return nil
              end
            elsif b == 91 # '['
              return nil if i + 2 >= len
              return nil if pat.getbyte(i + 1) == 94 # '^' negated

              close = pat.byteindex("]", i + 1)
              return nil unless close

              span = close - (i + 1)
              if span == 1
                c0 = pat.getbyte(i + 1)
                return nil if c0 == 92 || c0 == 91 || c0 == 93 || c0 == 94 || c0 == 45

                lo = c0
                hi = c0
              elsif span == 3 && pat.getbyte(i + 2) == 45
                c0 = pat.getbyte(i + 1)
                c2 = pat.getbyte(i + 3)
                return nil if c0 == 92 || c0 == 91 || c0 == 93 || c0 == 94 || c0 == 45
                return nil if c2 == 92 || c2 == 91 || c2 == 93 || c2 == 94 || c2 == 45
                return nil if c0 > c2

                lo = c0
                hi = c2
              else
                return nil
              end
              i = close + 1
            elsif b == 124 || b == 40 || b == 41 || b == 42 || b == 43 || b == 63 ||
                  b == 123 || b == 125 || b == 46 || b == 94 || b == 36 || b == 93
              return nil
            elsif b >= 32 && b <= 126
              lo = b
              hi = b
              i += 1
            else
              return nil
            end

            rep = 1
            if i < len
              qb = pat.getbyte(i)
              if qb == 123 # '{'
                close = pat.byteindex("}", i + 1)
                return nil if close.nil? || close <= i + 1

                val = 0
                j = i + 1
                while j < close
                  db = pat.getbyte(j)
                  return nil unless db >= 48 && db <= 57

                  val = val * 10 + (db - 48)
                  return nil if val > 64

                  j += 1
                end
                return nil if val == 0

                rep = val
                i = close + 1
              elsif qb == 42 || qb == 43 || qb == 63 # *, +, ?
                return nil
              end
            end

            return nil if los.length + rep > 64

            r = 0
            while r < rep
              los << lo
              his << hi
              r += 1
            end
          end

          return nil if los.empty?

          [los.freeze, his.freeze].freeze
        end

        # Compile an XSD 1.0 regular expression pattern into a Ruby Regexp.
        # XSD regexes are implicitly anchored to the entire string.
        def compile_xsd_regex(pattern)
          cache = Thread.current[:nokogiri_xsd_regex_cache] || (Thread.current[:nokogiri_xsd_regex_cache] = {})
          cached = cache[pattern]
          return cached if cached

          ruby_src = translate_xsd_regex(pattern)
          re = Regexp.new("\\A(?:#{ruby_src})\\z")
          cache.clear if cache.size >= 1024
          cache[pattern.frozen? ? pattern : -pattern] = re
          re
        rescue RegexpError
          # Fallback to direct compilation if a complex expression fails translation
          Regexp.new("\\A(?:#{pattern})\\z")
        end

        def translate_xsd_regex(pat)
          out = +""
          i = 0
          len = pat.length
          in_class = 0 # nesting depth for character classes

          while i < len
            ch = pat[i]

            if ch == "\\" && i + 1 < len
              nxt = pat[i + 1]
              case nxt
              when "i"
                out << (in_class > 0 ? NAME_START_CHAR_CLASS : "[#{NAME_START_CHAR_CLASS}]")
                i += 2
              when "I"
                out << "[^#{NAME_START_CHAR_CLASS}]"
                i += 2
              when "c"
                out << (in_class > 0 ? NAME_CHAR_CLASS : "[#{NAME_CHAR_CLASS}]")
                i += 2
              when "C"
                out << "[^#{NAME_CHAR_CLASS}]"
                i += 2
              when "d"
                out << (in_class > 0 ? "\\p{Nd}" : "\\p{Nd}")
                i += 2
              when "D"
                out << "\\P{Nd}"
                i += 2
              when "s"
                out << (in_class > 0 ? " \\t\\r\\n" : "[ \\t\\r\\n]")
                i += 2
              when "S"
                out << "[^ \\t\\r\\n]"
                i += 2
              when "w"
                out << "[^\\p{P}\\p{Z}\\p{C}]"
                i += 2
              when "W"
                out << "[\\p{P}\\p{Z}\\p{C}]"
                i += 2
              when "p", "P"
                if i + 2 < len && pat[i + 2] == "{"
                  close_idx = pat.index("}", i + 3)
                  if close_idx
                    prop = pat[(i + 3)...close_idx]
                    neg = (nxt == "P")
                    if prop.start_with?("Is")
                      block_name = prop[2..]
                      if (range = UNICODE_BLOCKS[block_name])
                        if neg
                          out << "[^#{range}]"
                        elsif in_class > 0
                          out << range
                        else
                          out << "[#{range}]"
                        end
                      else
                        out << "\\#{nxt}{#{block_name}}"
                      end
                    else
                      out << "\\#{nxt}{#{prop}}"
                    end
                    i = close_idx + 1
                    next
                  end
                end
                out << "\\" << nxt
                i += 2
              else
                out << "\\" << nxt
                i += 2
              end
            elsif ch == "["
              if in_class > 0 && out.end_with?("-")
                # Character class subtraction:
                # [a-z-[d-f]] -> [a-z&&[^d-f]]
                # [a-z-[^d-f]] -> [a-z&&[d-f]]
                out.chop! # remove trailing '-'
                if i + 1 < len && pat[i + 1] == "^"
                  out << "&&["
                  in_class += 1
                  i += 2
                else
                  out << "&&[^"
                  in_class += 1
                  i += 1
                end
              else
                in_class += 1
                out << "["
                i += 1
              end
            elsif ch == "]"
              in_class -= 1 if in_class > 0
              out << "]"
              i += 1
            elsif ch == "." && in_class == 0
              out << "[^\\r\\n]"
              i += 1
            else
              out << ch
              i += 1
            end
          end

          out
        end

        # Security check matching Nokogiri's GHSA-vr8q-g5c7-m54m / GHSA-8678-w3jw-xfc2 rules.
        # Returns true only if the effective resource (resolving system_id against base_uri)
        # is provably a local filesystem path or localhost file:// URI with no UNC path.
        def local_resource?(system_id, base_uri = nil)
          return true if system_id.nil?

          str = system_id.to_s
          # Reject raw backslashes immediately (e.g. \\host\share)
          return false if str.include?("\\")

          # Reject Windows drive letters like C:/...
          return false if /\A[A-Za-z]:[\/\\]/.match?(str)

          uri = URI.parse(str)
          if base_uri && !base_uri.empty?
            base_str = base_uri.to_s
            return false if base_str.include?("\\")

            base = URI.parse(base_str)
            # Reject schemeless network-path references like //host/share.xsd
            if uri.scheme.nil? && str.start_with?("//")
              return false
            end

            if base.scheme
              uri = base.merge(uri) unless base.opaque
            else
              return false unless local_uri?(base)
            end
          end

          local_uri?(uri)
        rescue URI::Error, ArgumentError
          false
        end

        # Resolve a local schemaLocation / href relative to base_uri or current directory.
        # Returns an existing local file path String, or nil if blocked / not found.
        def resolve_local_path(location, base_uri = nil)
          return nil if location.nil? || location.empty?
          return nil unless local_resource?(location, base_uri)

          # Convert file:// URI to filesystem path if needed
          loc_path = file_uri_to_path(location)
          return loc_path if loc_path && File.file?(loc_path)

          # Try relative to base_uri directory
          if base_uri && !base_uri.empty?
            base_path = file_uri_to_path(base_uri)
            if base_path
              dir = File.directory?(base_path) ? base_path : File.dirname(base_path)
              candidate = File.expand_path(loc_path || location, dir)
              return candidate if File.file?(candidate)
            end
          end

          # Fallback: relative to current working directory
          if loc_path
            candidate = File.expand_path(loc_path)
            return candidate if File.file?(candidate)
          end

          nil
        end

        private

        def local_uri?(uri)
          scheme = uri.scheme
          if scheme && !scheme.casecmp("file").zero?
            return false
          end

          # Opaque "file:schema.xsd" has opaque != nil and path == nil
          return false if uri.opaque

          # Authority / host check: only nil, empty, or "localhost" allowed
          host = uri.host
          if host && !host.empty? && !host.casecmp("localhost").zero?
            return false
          end

          # Decoded path check for UNC paths (//host/share, %2f%2f, %5c%5c)
          raw_path = uri.path
          if raw_path
            decoded = URI.decode_www_form_component(raw_path.gsub("+", "%2B"))
            return false if decoded.start_with?("//") || decoded.include?("\\")
          end

          true
        end

        def file_uri_to_path(str)
          if str.start_with?("file:") || str.start_with?("FILE:")
            uri = URI.parse(str)
            return nil if uri.opaque

            path = uri.path
            return nil unless path

            URI.decode_www_form_component(path.gsub("+", "%2B"))
          else
            str
          end
        rescue URI::InvalidURIError
          nil
        end

        def invalid(str, msg)
          ParsedValue.new(false, str, nil, nil, nil, nil, msg)
        end

        def resolve_bound(bound, base_type_name)
          return bound unless bound.is_a?(String)
          return bound unless base_type_name

          pv = parse_builtin(base_type_name, bound)
          pv.valid ? pv.value : nil
        end

        def valid_any_uri?(str)
          return true if str.empty?
          # Reject multiple '#' fragment delimiters
          first_hash = str.byteindex("#")
          return false if first_hash && str.byteindex("#", first_hash + 1)

          # Check percent-escapes are valid %HH
          i = 0
          len = str.bytesize
          while i < len
            b = str.getbyte(i)
            if b == 37 # '%'
              return false if i + 2 >= len
              return false unless hex_byte?(str.getbyte(i + 1)) && hex_byte?(str.getbyte(i + 2))

              i += 3
            else
              i += 1
            end
          end
          true
        end

        def hex_byte?(b)
          (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
        end

        def parse_decimal(str)
          m = RE_DECIMAL.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:decimal'") unless m

          sign = m[1] == "-" ? -1 : 1
          int_part  = m[2] || "0"
          frac_part = m[3] || m[4] || ""

          # Strip leading zeros from integer part and trailing zeros from fraction part for value space
          int_sig  = int_part.sub(/\A0+/, "")
          frac_sig = frac_part.sub(/0+\z/, "")

          frac_digits = frac_sig.length
          total_digits = int_sig.length + frac_digits
          total_digits = 1 if total_digits == 0 # value 0 has 1 total digit

          # Exact Rational representation for lossless value-space comparison
          num_str = int_sig.empty? && frac_sig.empty? ? "0" : "#{int_sig}#{frac_sig}"
          val = Rational(sign * num_str.to_i, 10**frac_digits)

          ParsedValue.new(true, str, val, nil, total_digits, frac_digits, nil)
        end

        def parse_integer(type_name, str)
          unless RE_INTEGER.match?(str)
            return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:#{type_name}'")
          end

          val = str.to_i
          bounds = INTEGER_BOUNDS[type_name]
          if bounds
            min_v = bounds[0]
            max_v = bounds[1]
            if (min_v && val < min_v) || (max_v && val > max_v)
              return invalid(str, "'#{str}' is out of range for 'xs:#{type_name}'")
            end
          end

          sig = val.abs.to_s
          ParsedValue.new(true, str, val, nil, sig.length, 0, nil)
        end

        def parse_float(type_name, str)
          case str
          when "INF"
            ParsedValue.new(true, str, Float::INFINITY, nil, nil, nil, nil)
          when "-INF"
            ParsedValue.new(true, str, -Float::INFINITY, nil, nil, nil, nil)
          when "NaN"
            ParsedValue.new(true, str, Float::NAN, nil, nil, nil, nil)
          else
            unless RE_FLOAT.match?(str)
              return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:#{type_name}'")
            end

            ParsedValue.new(true, str, str.to_f, nil, nil, nil, nil)
          end
        end

        def leap_year?(year)
          (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        end

        def max_day_in_month(year, month)
          return 29 if month == 2 && leap_year?(year)

          DAYS_IN_MONTH[month]
        end

        def parse_tz(tz_str, tz_sign, tz_h, tz_m)
          return [0, false] if tz_str.nil?
          return [0, true] if tz_str == "Z"

          h = tz_h.to_i
          m = tz_m.to_i
          return nil if h > 14 || m > 59 || (h == 14 && m != 0)

          offset = (h * 3600) + (m * 60)
          offset = -offset if tz_sign == "-"
          [offset, true]
        end

        def parse_datetime(str)
          m = RE_DATETIME.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:dateTime'") unless m

          neg = m[1] == "-"
          year_str = m[2]
          # Leading zeros disallowed on >4-digit years
          return invalid(str, "'#{str}' has invalid leading zero in year") if year_str.length > 4 && year_str.start_with?("0")

          year = year_str.to_i
          return invalid(str, "'#{str}' year 0000 is invalid in XSD 1.0") if year == 0

          year = -year if neg
          month = m[3].to_i
          day   = m[4].to_i
          hour  = m[5].to_i
          min   = m[6].to_i
          sec   = m[7].to_i
          frac  = m[8] ? Rational(m[8].to_i, 10**m[8].length) : Rational(0, 1)

          return invalid(str, "'#{str}' has invalid month/day") if month < 1 || month > 12 || day < 1 || day > max_day_in_month(year, month)

          if hour == 24
            return invalid(str, "'#{str}' invalid 24:xx time") unless min == 0 && sec == 0 && frac == 0
          elsif hour > 23 || min > 59 || sec > 59
            return invalid(str, "'#{str}' has invalid time component")
          end

          tz_info = parse_tz(m[9], m[10], m[11], m[12])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(year, month, day, hour, min, sec, frac, tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:dateTime, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_date(str)
          m = RE_DATE.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:date'") unless m

          neg = m[1] == "-"
          year_str = m[2]
          return invalid(str, "'#{str}' has invalid leading zero in year") if year_str.length > 4 && year_str.start_with?("0")

          year = year_str.to_i
          return invalid(str, "'#{str}' year 0000 is invalid in XSD 1.0") if year == 0

          year = -year if neg
          month = m[3].to_i
          day   = m[4].to_i
          return invalid(str, "'#{str}' has invalid month/day") if month < 1 || month > 12 || day < 1 || day > max_day_in_month(year, month)

          tz_info = parse_tz(m[5], m[6], m[7], m[8])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(year, month, day, 0, 0, 0, 0, tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:date, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_time(str)
          m = RE_TIME.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:time'") unless m

          hour = m[1].to_i
          min  = m[2].to_i
          sec  = m[3].to_i
          frac = m[4] ? Rational(m[4].to_i, 10**m[4].length) : Rational(0, 1)

          if hour == 24
            return invalid(str, "'#{str}' invalid 24:xx time") unless min == 0 && sec == 0 && frac == 0
          elsif hour > 23 || min > 59 || sec > 59
            return invalid(str, "'#{str}' has invalid time component")
          end

          tz_info = parse_tz(m[5], m[6], m[7], m[8])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          secs = (hour * 3600) + (min * 60) + sec + frac - tz_info[0]
          ParsedValue.new(true, str, TemporalValue.new(:time, secs, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_gyear(str)
          m = RE_GYEAR.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:gYear'") unless m

          neg = m[1] == "-"
          year_str = m[2]
          return invalid(str, "'#{str}' has invalid leading zero in year") if year_str.length > 4 && year_str.start_with?("0")

          year = year_str.to_i
          return invalid(str, "'#{str}' year 0000 is invalid in XSD 1.0") if year == 0

          year = -year if neg
          tz_info = parse_tz(m[3], m[4], m[5], m[6])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(year, 1, 1, 0, 0, 0, Rational(0, 1), tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:gYear, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_gyear_month(str)
          m = RE_GYM.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:gYearMonth'") unless m

          neg = m[1] == "-"
          year_str = m[2]
          return invalid(str, "'#{str}' has invalid leading zero in year") if year_str.length > 4 && year_str.start_with?("0")

          year = year_str.to_i
          return invalid(str, "'#{str}' year 0000 is invalid in XSD 1.0") if year == 0

          year = -year if neg
          month = m[3].to_i
          return invalid(str, "'#{str}' has invalid month") if month < 1 || month > 12

          tz_info = parse_tz(m[4], m[5], m[6], m[7])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(year, month, 1, 0, 0, 0, Rational(0, 1), tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:gYearMonth, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_gmonth(str)
          m = RE_GMONTH.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:gMonth'") unless m

          month = m[1].to_i
          return invalid(str, "'#{str}' has invalid month") if month < 1 || month > 12

          tz_info = parse_tz(m[2], m[3], m[4], m[5])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(2004, month, 1, 0, 0, 0, Rational(0, 1), tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:gMonth, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_gmonth_day(str)
          m = RE_GMD.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:gMonthDay'") unless m

          month = m[1].to_i
          day   = m[2].to_i
          return invalid(str, "'#{str}' has invalid month/day") if month < 1 || month > 12 || day < 1 || day > max_day_in_month(2004, month)

          tz_info = parse_tz(m[3], m[4], m[5], m[6])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(2004, month, day, 0, 0, 0, Rational(0, 1), tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:gMonthDay, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_gday(str)
          m = RE_GDAY.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:gDay'") unless m

          day = m[1].to_i
          return invalid(str, "'#{str}' has invalid day") if day < 1 || day > 31

          tz_info = parse_tz(m[2], m[3], m[4], m[5])
          return invalid(str, "'#{str}' has invalid timezone") unless tz_info

          epoch = compute_epoch_seconds(2004, 1, day, 0, 0, 0, Rational(0, 1), tz_info[0])
          ParsedValue.new(true, str, TemporalValue.new(:gDay, epoch, tz_info[1]), nil, nil, nil, nil)
        end

        def parse_duration(str)
          m = RE_DURATION.match(str)
          return invalid(str, "'#{str}' is not a valid value of the atomic type 'xs:duration'") unless m

          # Must have at least one component; if 'T' is present, must have at least one time component
          has_date = m[2] || m[3] || m[4]
          has_time = m[5] || m[6] || m[7]
          return invalid(str, "'#{str}' has no duration components") unless has_date || has_time
          return invalid(str, "'#{str}' has 'T' with no time components") if str.include?("T") && !has_time

          sign = m[1] == "-" ? -1 : 1
          months = (m[2].to_i * 12) + m[3].to_i
          sec_str = m[7]
          sec_rat = if sec_str
            if (dot = sec_str.byteindex("."))
              whole = sec_str.byteslice(0, dot).to_i
              frac_s = sec_str.byteslice(dot + 1, sec_str.bytesize - dot - 1)
              Rational(whole) + Rational(frac_s.to_i, 10**frac_s.length)
            else
              Rational(sec_str.to_i)
            end
          else
            Rational(0)
          end
          seconds = (m[4].to_i * 86_400) + (m[5].to_i * 3600) + (m[6].to_i * 60) + sec_rat

          ParsedValue.new(true, str, DurationValue.new(sign * months, sign * seconds), nil, nil, nil, nil)
        end

        def parse_base64(str)
          # Strip all XML whitespace inside base64Binary
          compact = str.delete(" \t\r\n")
          return ParsedValue.new(true, str, "", 0, nil, nil, nil) if compact.empty?

          len = compact.bytesize
          return invalid(str, "'#{str}' is not a valid base64Binary value") unless (len % 4) == 0

          # Validate grammar: [A-Za-z0-9+/]* with optional '=' or '==' padding at end
          pad = 0
          if compact.getbyte(len - 1) == 61 # '='
            pad = 1
            pad = 2 if len >= 2 && compact.getbyte(len - 2) == 61
          end

          body_end = len - pad
          i = 0
          while i < body_end
            b = compact.getbyte(i)
            unless (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
                   (b >= 48 && b <= 57) || b == 43 || b == 47
              return invalid(str, "'#{str}' is not a valid base64Binary value")
            end
            i += 1
          end

          # Per XSD 1.0 E2-54, check canonical trailing pad bits
          if pad == 1
            last_ch = compact.getbyte(body_end - 1)
            unless b64_val(last_ch) & 0x03 == 0
              return invalid(str, "'#{str}' has non-zero padding bits in base64Binary")
            end
          elsif pad == 2
            last_ch = compact.getbyte(body_end - 1)
            unless b64_val(last_ch) & 0x0F == 0
              return invalid(str, "'#{str}' has non-zero padding bits in base64Binary")
            end
          end

          decoded_bytes = ((len / 4) * 3) - pad
          ParsedValue.new(true, str, compact, decoded_bytes, nil, nil, nil)
        end

        def b64_val(b)
          if b >= 65 && b <= 90
            b - 65
          elsif b >= 97 && b <= 122
            b - 71
          elsif b >= 48 && b <= 57
            b + 4
          elsif b == 43
            62
          else
            63
          end
        end

        # Proleptic Gregorian days since epoch (exact integer arithmetic for arbitrary years)
        def compute_epoch_seconds(year, month, day, hour, min, sec, frac, tz_offset)
          # Astronomical year numbering: XSD year -1 is astronomical 0
          y = year < 0 ? year + 1 : year
          m = month
          if m <= 2
            y -= 1
            m += 12
          end
          era = y >= 0 ? y / 400 : (y - 399) / 400
          yoe = y - (era * 400)
          doy = ((153 * (m - 3)) + 2) / 5 + day - 1
          doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy
          days = (era * 146_097) + doe - 719_468

          (days * 86_400) + (hour * 3600) + (min * 60) + sec + frac - tz_offset
        end
      end
    end
  end
end
