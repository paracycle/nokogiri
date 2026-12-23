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

      # Ruby 3.2 supports bytesplice but not its replacement-range arguments (added in 3.3).
      BYTESPLICE_SOURCE_RANGE = !RUBY_VERSION.start_with?("3.2.")
      private_constant :BYTESPLICE_SOURCE_RANGE

      # Per-Thread/Ractor bounded direct-mapped Fixnum-packed name & value interning caches.
      # Fetched ONCE per XmlParser#initialize (~8 ns/doc, 0 overhead in hot loops, 100% Thread- & Ractor-safe).
      class Cache
        attr_reader :name1_k, :name1_v, :name1_hash,
                    :name2_k1, :name2_k2, :name2_v, :name2_hash,
                    :name3_k1, :name3_k2, :name3_k3, :name3_v, :name3_hash,
                    :qname_keys, :qname_prefs, :qname_locals, :qname_hash,
                    :val7_k, :val7_s, :cp_buf

        def initialize
          @name1_k      = Array.new(1024, 0)
          @name1_v      = Array.new(1024)
          @name1_hash   = {}

          @name2_k1     = Array.new(1024, 0)
          @name2_k2     = Array.new(1024, 0)
          @name2_v      = Array.new(1024)
          @name2_hash   = {}

          @name3_k1     = Array.new(512, 0)
          @name3_k2     = Array.new(512, 0)
          @name3_k3     = Array.new(512, 0)
          @name3_v      = Array.new(512)
          @name3_hash   = {}

          @qname_keys   = Array.new(128)
          @qname_prefs  = Array.new(128)
          @qname_locals = Array.new(128)
          @qname_hash   = {}

          @val7_k       = Array.new(1024, 0)
          @val7_s       = Array.new(1024)
          @cp_buf       = String.new("\0\0\0\0", encoding: Encoding::ASCII_8BIT)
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
      MAX_DEPTH                  = 256
      MAX_DEPTH_HUGE             = 2048

      OPT_RECOVER  = XML::ParseOptions::RECOVER
      OPT_NOENT    = XML::ParseOptions::NOENT
      OPT_DTDLOAD  = XML::ParseOptions::DTDLOAD
      OPT_DTDATTR  = XML::ParseOptions::DTDATTR
      OPT_DTDVALID = XML::ParseOptions::DTDVALID
      OPT_NOERROR  = XML::ParseOptions::NOERROR
      OPT_NOBLANKS = XML::ParseOptions::NOBLANKS
      OPT_NOCDATA  = XML::ParseOptions::NOCDATA
      OPT_NONET     = XML::ParseOptions::NONET
      OPT_NSCLEAN   = XML::ParseOptions::NSCLEAN
      OPT_HUGE      = XML::ParseOptions::HUGE
      OPT_OLD10     = XML::ParseOptions::OLD10
      OPT_BIG_LINES = XML::ParseOptions::BIG_LINES

      # Merged sorted [lo, hi] codepoint pairs (>= 0x80) from libxml2 chvalid / XML 1.0 Editions 1-4 (OLD10).
      OLD10_START_RANGES = [
        0xC0, 0xD6, 0xD8, 0xF6, 0xF8, 0x131, 0x134, 0x13E, 0x141, 0x148, 0x14A, 0x17E, 0x180, 0x1C3, 0x1CD, 0x1F0,
        0x1F4, 0x1F5, 0x1FA, 0x217, 0x250, 0x2A8, 0x2BB, 0x2C1, 0x386, 0x386, 0x388, 0x38A, 0x38C, 0x38C, 0x38E, 0x3A1,
        0x3A3, 0x3CE, 0x3D0, 0x3D6, 0x3DA, 0x3DA, 0x3DC, 0x3DC, 0x3DE, 0x3DE, 0x3E0, 0x3E0, 0x3E2, 0x3F3, 0x401, 0x40C,
        0x40E, 0x44F, 0x451, 0x45C, 0x45E, 0x481, 0x490, 0x4C4, 0x4C7, 0x4C8, 0x4CB, 0x4CC, 0x4D0, 0x4EB, 0x4EE, 0x4F5,
        0x4F8, 0x4F9, 0x531, 0x556, 0x559, 0x559, 0x561, 0x586, 0x5D0, 0x5EA, 0x5F0, 0x5F2, 0x621, 0x63A, 0x641, 0x64A,
        0x671, 0x6B7, 0x6BA, 0x6BE, 0x6C0, 0x6CE, 0x6D0, 0x6D3, 0x6D5, 0x6D5, 0x6E5, 0x6E6, 0x905, 0x939, 0x93D, 0x93D,
        0x958, 0x961, 0x985, 0x98C, 0x98F, 0x990, 0x993, 0x9A8, 0x9AA, 0x9B0, 0x9B2, 0x9B2, 0x9B6, 0x9B9, 0x9DC, 0x9DD,
        0x9DF, 0x9E1, 0x9F0, 0x9F1, 0xA05, 0xA0A, 0xA0F, 0xA10, 0xA13, 0xA28, 0xA2A, 0xA30, 0xA32, 0xA33, 0xA35, 0xA36,
        0xA38, 0xA39, 0xA59, 0xA5C, 0xA5E, 0xA5E, 0xA72, 0xA74, 0xA85, 0xA8B, 0xA8D, 0xA8D, 0xA8F, 0xA91, 0xA93, 0xAA8,
        0xAAA, 0xAB0, 0xAB2, 0xAB3, 0xAB5, 0xAB9, 0xABD, 0xABD, 0xAE0, 0xAE0, 0xB05, 0xB0C, 0xB0F, 0xB10, 0xB13, 0xB28,
        0xB2A, 0xB30, 0xB32, 0xB33, 0xB36, 0xB39, 0xB3D, 0xB3D, 0xB5C, 0xB5D, 0xB5F, 0xB61, 0xB85, 0xB8A, 0xB8E, 0xB90,
        0xB92, 0xB95, 0xB99, 0xB9A, 0xB9C, 0xB9C, 0xB9E, 0xB9F, 0xBA3, 0xBA4, 0xBA8, 0xBAA, 0xBAE, 0xBB5, 0xBB7, 0xBB9,
        0xC05, 0xC0C, 0xC0E, 0xC10, 0xC12, 0xC28, 0xC2A, 0xC33, 0xC35, 0xC39, 0xC60, 0xC61, 0xC85, 0xC8C, 0xC8E, 0xC90,
        0xC92, 0xCA8, 0xCAA, 0xCB3, 0xCB5, 0xCB9, 0xCDE, 0xCDE, 0xCE0, 0xCE1, 0xD05, 0xD0C, 0xD0E, 0xD10, 0xD12, 0xD28,
        0xD2A, 0xD39, 0xD60, 0xD61, 0xE01, 0xE2E, 0xE30, 0xE30, 0xE32, 0xE33, 0xE40, 0xE45, 0xE81, 0xE82, 0xE84, 0xE84,
        0xE87, 0xE88, 0xE8A, 0xE8A, 0xE8D, 0xE8D, 0xE94, 0xE97, 0xE99, 0xE9F, 0xEA1, 0xEA3, 0xEA5, 0xEA5, 0xEA7, 0xEA7,
        0xEAA, 0xEAB, 0xEAD, 0xEAE, 0xEB0, 0xEB0, 0xEB2, 0xEB3, 0xEBD, 0xEBD, 0xEC0, 0xEC4, 0xF40, 0xF47, 0xF49, 0xF69,
        0x10A0, 0x10C5, 0x10D0, 0x10F6, 0x1100, 0x1100, 0x1102, 0x1103, 0x1105, 0x1107, 0x1109, 0x1109, 0x110B, 0x110C, 0x110E, 0x1112,
        0x113C, 0x113C, 0x113E, 0x113E, 0x1140, 0x1140, 0x114C, 0x114C, 0x114E, 0x114E, 0x1150, 0x1150, 0x1154, 0x1155, 0x1159, 0x1159,
        0x115F, 0x1161, 0x1163, 0x1163, 0x1165, 0x1165, 0x1167, 0x1167, 0x1169, 0x1169, 0x116D, 0x116E, 0x1172, 0x1173, 0x1175, 0x1175,
        0x119E, 0x119E, 0x11A8, 0x11A8, 0x11AB, 0x11AB, 0x11AE, 0x11AF, 0x11B7, 0x11B8, 0x11BA, 0x11BA, 0x11BC, 0x11C2, 0x11EB, 0x11EB,
        0x11F0, 0x11F0, 0x11F9, 0x11F9, 0x1E00, 0x1E9B, 0x1EA0, 0x1EF9, 0x1F00, 0x1F15, 0x1F18, 0x1F1D, 0x1F20, 0x1F45, 0x1F48, 0x1F4D,
        0x1F50, 0x1F57, 0x1F59, 0x1F59, 0x1F5B, 0x1F5B, 0x1F5D, 0x1F5D, 0x1F5F, 0x1F7D, 0x1F80, 0x1FB4, 0x1FB6, 0x1FBC, 0x1FBE, 0x1FBE,
        0x1FC2, 0x1FC4, 0x1FC6, 0x1FCC, 0x1FD0, 0x1FD3, 0x1FD6, 0x1FDB, 0x1FE0, 0x1FEC, 0x1FF2, 0x1FF4, 0x1FF6, 0x1FFC, 0x2126, 0x2126,
        0x212A, 0x212B, 0x212E, 0x212E, 0x2180, 0x2182, 0x3007, 0x3007, 0x3021, 0x3029, 0x3041, 0x3094, 0x30A1, 0x30FA, 0x3105, 0x312C,
        0x4E00, 0x9FA5, 0xAC00, 0xD7A3,
      ].freeze

      OLD10_CHAR_RANGES = [
        0xB7, 0xB7, 0xC0, 0xD6, 0xD8, 0xF6, 0xF8, 0x131, 0x134, 0x13E, 0x141, 0x148, 0x14A, 0x17E, 0x180, 0x1C3,
        0x1CD, 0x1F0, 0x1F4, 0x1F5, 0x1FA, 0x217, 0x250, 0x2A8, 0x2BB, 0x2C1, 0x2D0, 0x2D1, 0x300, 0x345, 0x360, 0x361,
        0x386, 0x38A, 0x38C, 0x38C, 0x38E, 0x3A1, 0x3A3, 0x3CE, 0x3D0, 0x3D6, 0x3DA, 0x3DA, 0x3DC, 0x3DC, 0x3DE, 0x3DE,
        0x3E0, 0x3E0, 0x3E2, 0x3F3, 0x401, 0x40C, 0x40E, 0x44F, 0x451, 0x45C, 0x45E, 0x481, 0x483, 0x486, 0x490, 0x4C4,
        0x4C7, 0x4C8, 0x4CB, 0x4CC, 0x4D0, 0x4EB, 0x4EE, 0x4F5, 0x4F8, 0x4F9, 0x531, 0x556, 0x559, 0x559, 0x561, 0x586,
        0x591, 0x5A1, 0x5A3, 0x5B9, 0x5BB, 0x5BD, 0x5BF, 0x5BF, 0x5C1, 0x5C2, 0x5C4, 0x5C4, 0x5D0, 0x5EA, 0x5F0, 0x5F2,
        0x621, 0x63A, 0x640, 0x652, 0x660, 0x669, 0x670, 0x6B7, 0x6BA, 0x6BE, 0x6C0, 0x6CE, 0x6D0, 0x6D3, 0x6D5, 0x6E8,
        0x6EA, 0x6ED, 0x6F0, 0x6F9, 0x901, 0x903, 0x905, 0x939, 0x93C, 0x94D, 0x951, 0x954, 0x958, 0x963, 0x966, 0x96F,
        0x981, 0x983, 0x985, 0x98C, 0x98F, 0x990, 0x993, 0x9A8, 0x9AA, 0x9B0, 0x9B2, 0x9B2, 0x9B6, 0x9B9, 0x9BC, 0x9BC,
        0x9BE, 0x9C4, 0x9C7, 0x9C8, 0x9CB, 0x9CD, 0x9D7, 0x9D7, 0x9DC, 0x9DD, 0x9DF, 0x9E3, 0x9E6, 0x9F1, 0xA02, 0xA02,
        0xA05, 0xA0A, 0xA0F, 0xA10, 0xA13, 0xA28, 0xA2A, 0xA30, 0xA32, 0xA33, 0xA35, 0xA36, 0xA38, 0xA39, 0xA3C, 0xA3C,
        0xA3E, 0xA42, 0xA47, 0xA48, 0xA4B, 0xA4D, 0xA59, 0xA5C, 0xA5E, 0xA5E, 0xA66, 0xA74, 0xA81, 0xA83, 0xA85, 0xA8B,
        0xA8D, 0xA8D, 0xA8F, 0xA91, 0xA93, 0xAA8, 0xAAA, 0xAB0, 0xAB2, 0xAB3, 0xAB5, 0xAB9, 0xABC, 0xAC5, 0xAC7, 0xAC9,
        0xACB, 0xACD, 0xAE0, 0xAE0, 0xAE6, 0xAEF, 0xB01, 0xB03, 0xB05, 0xB0C, 0xB0F, 0xB10, 0xB13, 0xB28, 0xB2A, 0xB30,
        0xB32, 0xB33, 0xB36, 0xB39, 0xB3C, 0xB43, 0xB47, 0xB48, 0xB4B, 0xB4D, 0xB56, 0xB57, 0xB5C, 0xB5D, 0xB5F, 0xB61,
        0xB66, 0xB6F, 0xB82, 0xB83, 0xB85, 0xB8A, 0xB8E, 0xB90, 0xB92, 0xB95, 0xB99, 0xB9A, 0xB9C, 0xB9C, 0xB9E, 0xB9F,
        0xBA3, 0xBA4, 0xBA8, 0xBAA, 0xBAE, 0xBB5, 0xBB7, 0xBB9, 0xBBE, 0xBC2, 0xBC6, 0xBC8, 0xBCA, 0xBCD, 0xBD7, 0xBD7,
        0xBE7, 0xBEF, 0xC01, 0xC03, 0xC05, 0xC0C, 0xC0E, 0xC10, 0xC12, 0xC28, 0xC2A, 0xC33, 0xC35, 0xC39, 0xC3E, 0xC44,
        0xC46, 0xC48, 0xC4A, 0xC4D, 0xC55, 0xC56, 0xC60, 0xC61, 0xC66, 0xC6F, 0xC82, 0xC83, 0xC85, 0xC8C, 0xC8E, 0xC90,
        0xC92, 0xCA8, 0xCAA, 0xCB3, 0xCB5, 0xCB9, 0xCBE, 0xCC4, 0xCC6, 0xCC8, 0xCCA, 0xCCD, 0xCD5, 0xCD6, 0xCDE, 0xCDE,
        0xCE0, 0xCE1, 0xCE6, 0xCEF, 0xD02, 0xD03, 0xD05, 0xD0C, 0xD0E, 0xD10, 0xD12, 0xD28, 0xD2A, 0xD39, 0xD3E, 0xD43,
        0xD46, 0xD48, 0xD4A, 0xD4D, 0xD57, 0xD57, 0xD60, 0xD61, 0xD66, 0xD6F, 0xE01, 0xE2E, 0xE30, 0xE3A, 0xE40, 0xE4E,
        0xE50, 0xE59, 0xE81, 0xE82, 0xE84, 0xE84, 0xE87, 0xE88, 0xE8A, 0xE8A, 0xE8D, 0xE8D, 0xE94, 0xE97, 0xE99, 0xE9F,
        0xEA1, 0xEA3, 0xEA5, 0xEA5, 0xEA7, 0xEA7, 0xEAA, 0xEAB, 0xEAD, 0xEAE, 0xEB0, 0xEB9, 0xEBB, 0xEBD, 0xEC0, 0xEC4,
        0xEC6, 0xEC6, 0xEC8, 0xECD, 0xED0, 0xED9, 0xF18, 0xF19, 0xF20, 0xF29, 0xF35, 0xF35, 0xF37, 0xF37, 0xF39, 0xF39,
        0xF3E, 0xF47, 0xF49, 0xF69, 0xF71, 0xF84, 0xF86, 0xF8B, 0xF90, 0xF95, 0xF97, 0xF97, 0xF99, 0xFAD, 0xFB1, 0xFB7,
        0xFB9, 0xFB9, 0x10A0, 0x10C5, 0x10D0, 0x10F6, 0x1100, 0x1100, 0x1102, 0x1103, 0x1105, 0x1107, 0x1109, 0x1109, 0x110B, 0x110C,
        0x110E, 0x1112, 0x113C, 0x113C, 0x113E, 0x113E, 0x1140, 0x1140, 0x114C, 0x114C, 0x114E, 0x114E, 0x1150, 0x1150, 0x1154, 0x1155,
        0x1159, 0x1159, 0x115F, 0x1161, 0x1163, 0x1163, 0x1165, 0x1165, 0x1167, 0x1167, 0x1169, 0x1169, 0x116D, 0x116E, 0x1172, 0x1173,
        0x1175, 0x1175, 0x119E, 0x119E, 0x11A8, 0x11A8, 0x11AB, 0x11AB, 0x11AE, 0x11AF, 0x11B7, 0x11B8, 0x11BA, 0x11BA, 0x11BC, 0x11C2,
        0x11EB, 0x11EB, 0x11F0, 0x11F0, 0x11F9, 0x11F9, 0x1E00, 0x1E9B, 0x1EA0, 0x1EF9, 0x1F00, 0x1F15, 0x1F18, 0x1F1D, 0x1F20, 0x1F45,
        0x1F48, 0x1F4D, 0x1F50, 0x1F57, 0x1F59, 0x1F59, 0x1F5B, 0x1F5B, 0x1F5D, 0x1F5D, 0x1F5F, 0x1F7D, 0x1F80, 0x1FB4, 0x1FB6, 0x1FBC,
        0x1FBE, 0x1FBE, 0x1FC2, 0x1FC4, 0x1FC6, 0x1FCC, 0x1FD0, 0x1FD3, 0x1FD6, 0x1FDB, 0x1FE0, 0x1FEC, 0x1FF2, 0x1FF4, 0x1FF6, 0x1FFC,
        0x20D0, 0x20DC, 0x20E1, 0x20E1, 0x2126, 0x2126, 0x212A, 0x212B, 0x212E, 0x212E, 0x2180, 0x2182, 0x3005, 0x3005, 0x3007, 0x3007,
        0x3021, 0x302F, 0x3031, 0x3035, 0x3041, 0x3094, 0x3099, 0x309A, 0x309D, 0x309E, 0x30A1, 0x30FA, 0x30FC, 0x30FE, 0x3105, 0x312C,
        0x4E00, 0x9FA5, 0xAC00, 0xD7A3,
      ].freeze

      RE_ENC_NAME = /\A[A-Za-z][A-Za-z0-9._-]*\z/.freeze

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

        def _decode_entities_into(str, doc, expand_custom, error_cb, depth = 0, active_entities = nil, stats = nil, huge = false, has_unloaded_ext_dtd = false, in_attr = false)
          len = str.bytesize
          amp = str.byteindex("&")
          return str unless amp

          out = String.new(capacity: len, encoding: str.encoding)
          pos = 0
          entities = doc ? doc._entities : nil

          while amp
            out << str.byteslice(pos, amp - pos) if amp > pos
            semi = str.byteindex(";", amp + 1)
            if semi && semi > amp + 1
              ref_start = amp + 1
              ref_len = semi - ref_start
              if str.getbyte(ref_start) == 35 # '#'
                cp = _parse_char_ref(str, ref_start + 1, semi)
                if cp && _valid_xml_char?(cp)
                  out << cp
                  pos = semi + 1
                  amp = str.byteindex("&", pos)
                  next
                else
                  error_cb&.call("Invalid charRef", 3)
                end
              else
                name = str.byteslice(ref_start, ref_len)
                if (pre = PREDEFINED_ENTITIES[name])
                  out << pre
                  pos = semi + 1
                  amp = str.byteindex("&", pos)
                  next
                elsif entities && (decl = entities[name])
                  if decl.entity_type == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
                    error_cb&.call("Entity reference to unparsed entity #{name}", 3)
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  elsif in_attr && decl.entity_type == XML::EntityDecl::EXTERNAL_GENERAL_PARSED
                    error_cb&.call("Attribute references external entity '#{name}'", 3)
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                  if doc && doc._standalone == "yes" &&
                     doc.external_subset&._has_entity?(name) &&
                     !doc.internal_subset&._has_entity?(name)
                    error_cb&.call("Entity(#{name}) document marked standalone but requires external subset", 3)
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                  if active_entities && active_entities[name]
                    error_cb&.call("Detected an entity reference loop", 3)
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                  val = decl.content
                  if val
                    if depth < MAX_ENTITY_EXPANSION_DEPTH
                      if stats
                        stats[0] += val.bytesize + 20
                        if !huge && stats[0] > 1_000_000 && stats[0] > stats[1] * 5
                          error_cb&.call("Maximum entity amplification factor exceeded, see xmlCtxtSetMaxAmplification.", 3)
                          return out
                        end
                      end
                      if in_attr
                        # In attribute values, literal newlines/tabs in replacement text become spaces
                        # BEFORE character references inside the replacement text are expanded (XML 1.0 §3.3.3).
                        if val.byteindex("<")
                          error_cb&.call("'<' in entity '#{name}' is not allowed in attributes values", 3)
                        end
                        if val.byteindex("\r") || val.byteindex("\n") || val.byteindex("\t")
                          val = val.tr("\r\n\t", "   ")
                        end
                      end
                      active_entities ||= {}
                      active_entities[name] = true
                      begin
                        expanded = if val.byteindex("&")
                          _decode_entities_into(val, doc, expand_custom, error_cb, depth + 1, active_entities, stats, huge, has_unloaded_ext_dtd, in_attr)
                        else
                          val
                        end
                        if !in_attr && expanded.byteindex("\r")
                          expanded = expanded.gsub("\r\n", "\n")
                          expanded.tr!("\r", "\n")
                        end
                        out << expanded
                      ensure
                        active_entities.delete(name)
                      end
                    else
                      error_cb&.call("Detected an entity reference loop", 3)
                    end
                    pos = semi + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                else
                  error_cb&.call("Entity '#{name}' not defined", has_unloaded_ext_dtd ? 1 : 3)
                  pos = semi + 1
                  amp = str.byteindex("&", pos)
                  next
                end
              end
            else
              error_cb&.call("xmlParseEntityRef: no name", 3)
            end

            out << "&"
            pos = amp + 1
            amp = str.byteindex("&", pos)
          end

          out << str.byteslice(pos, len - pos) if pos < len
          out
        end

        def _expand_entity_value_charrefs(raw, error_cb = nil)
          return raw unless raw && raw.byteindex("&")

          len = raw.bytesize
          amp = raw.byteindex("&")
          out = String.new(capacity: len, encoding: raw.encoding)
          pos = 0
          while amp
            if amp + 1 < len && raw.getbyte(amp + 1) == 35 # '&#'
              semi = raw.byteindex(";", amp + 2)
              if semi
                cp = _parse_char_ref(raw, amp + 2, semi)
                if cp && _valid_xml_char?(cp)
                  out << raw.byteslice(pos, amp - pos) if amp > pos
                  out << cp
                  pos = semi + 1
                  amp = raw.byteindex("&", pos)
                  next
                else
                  error_cb&.call("Invalid charRef", 3)
                end
              else
                error_cb&.call("Invalid charRef", 3)
              end
            end
            out << raw.byteslice(pos, amp - pos + 1)
            pos = amp + 1
            amp = raw.byteindex("&", pos)
          end
          out << raw.byteslice(pos, len - pos) if pos < len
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
        @has_nul           = false
        @scrubbed_offsets  = nil
        @recover           = (options_int & OPT_RECOVER) > 0
        @noent             = (options_int & OPT_NOENT) > 0
        @dtdvalid          = (options_int & OPT_DTDVALID) > 0
        @dtdattr           = (options_int & (OPT_DTDATTR | OPT_DTDVALID)) > 0
        @noblanks          = (options_int & OPT_NOBLANKS) > 0
        @nocdata           = (options_int & OPT_NOCDATA) > 0
        @nsclean           = (options_int & OPT_NSCLEAN) > 0
        @huge              = (options_int & OPT_HUGE) > 0
        @max_depth         = @huge ? MAX_DEPTH_HUGE : MAX_DEPTH
        @halted            = false
        @old10             = (options_int & OPT_OLD10) > 0
        @big_lines         = (options_int & OPT_BIG_LINES) > 0
        @has_unloaded_ext_dtd = false
        @has_dtd_attrs     = false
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
        @next_lt           = 0
        @next_cdend        = 0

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
        @active_entities   = nil
        @entity_stats      = nil
        @in_entity         = false
        @entity_err_cb     = nil

        cache = Thread.current[:nokogiri_xml_parser_cache] || (Thread.current[:nokogiri_xml_parser_cache] = Cache.new)
        @cache             = cache
        @name1_k           = cache.name1_k
        @name1_v           = cache.name1_v
        @name2_k1          = cache.name2_k1
        @name2_k2          = cache.name2_k2
        @name2_v           = cache.name2_v
        @name3_k1          = cache.name3_k1
        @name3_k2          = cache.name3_k2
        @name3_k3          = cache.name3_k3
        @name3_v           = cache.name3_v
        @qname_keys        = cache.qname_keys
        @qname_prefs       = cache.qname_prefs
        @qname_locals      = cache.qname_locals
        @val7_k            = cache.val7_k
        @val7_s            = cache.val7_s
        @cp_buf            = cache.cp_buf
        @dtd_base_dir      = nil
        @dtd_inputs        = nil
        @dtd_is_external   = false
        @dtd_in_pe         = false
        @has_ext_dtd_decl  = false
        @has_pe_ref        = false
      end

      def parse_document
        prepare_input(@raw_input, @explicit_encoding)
        return @doc if @len == 0

        if @str.getbyte(0) == 0
          raise XML::SyntaxError.new(
            "1:1: FATAL: Document is empty",
            domain: 1,
            code: 4,
            level: 3,
            file: @url,
            line: 1,
            column: 1,
          )
        end

        @has_nul = !@str.byteindex("\0").nil?
        @is_ascii = @str.ascii_only? ? 1 : 0
        unless @recover
          if (m = @str.match(/[\x00-\x08\x0B\x0C\x0E-\x1F]/))
            record_error("PCDATA invalid Char value #{m[0].getbyte(0)}")
          end
          if @is_ascii == 0
            if @str.byteindex("\uFFFE")
              record_error("PCDATA invalid Char value 65534")
            elsif @str.byteindex("\uFFFF")
              record_error("PCDATA invalid Char value 65535")
            end
          end
        end
        @doc._source_bytesize = @len
        parse_loop(@doc, false)

        # Check for unclosed elements at EOF
        unless @halted
          if @depth > 0
            unclosed = @qname_stack[@depth]
            record_error("Premature end of data in tag #{unclosed} line #{@line}")
          elsif !@has_root
            record_error("Start tag expected, '<' not found")
          end
        end

        if @dtdvalid
          run_parse_time_dtd_validation
        end

        @doc
      end

      def run_parse_time_dtd_validation
        int_dtd = @doc.internal_subset
        ext_dtd = @doc.external_subset
        if int_dtd.nil? && ext_dtd.nil?
          record_error("Validation failed: no DTD found !", level: 2, code: 500, domain: 23)
          return
        end
        errs = Pure::DtdValidator.validate(int_dtd || ext_dtd, @doc, external_subset: ext_dtd, old10: @old10, check_schema_vcs: true)
        @doc.errors.concat(errs) unless errs.empty?
      end

      def parse_fragment_into(wrapper, context_node, active_entities: nil, entity_stats: nil, in_entity: false, strip_text_decl: false)
        @active_entities = active_entities if active_entities
        @entity_stats    = entity_stats if entity_stats
        @in_entity       = in_entity

        prepare_input(@raw_input, @explicit_encoding)
        return if @len == 0

        @has_nul = !@str.byteindex("\0").nil?

        if strip_text_decl && @len >= 6 && @str.getbyte(0) == 60 && @str.getbyte(1) == 63 &&
           @str.getbyte(2) == 120 && @str.getbyte(3) == 109 && @str.getbyte(4) == 108
          b5 = @str.getbyte(5)
          if b5 == 32 || b5 == 9 || b5 == 10 || b5 == 13
            close = @str.byteindex("?>", 6)
            if close
              validate_text_decl(@str, 6, close) unless @recover
              @str = @str.byteslice(close + 2, @len - close - 2)
              @len = @str.bytesize
              return if @len == 0
            else
              record_error("parsing XML declaration: '?>' expected")
            end
          end
        end

        @is_ascii = @str.ascii_only? ? 1 : 0
        unless @recover
          if (m = @str.match(/[\x00-\x08\x0B\x0C\x0E-\x1F]/))
            record_error("PCDATA invalid Char value #{m[0].getbyte(0)}")
          end
          if @is_ascii == 0
            if @str.byteindex("\uFFFE")
              record_error("PCDATA invalid Char value 65534")
            elsif @str.byteindex("\uFFFF")
              record_error("PCDATA invalid Char value 65535")
            end
          end
        end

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
        @has_dtd_attrs = true if (@doc.internal_subset && !@doc.internal_subset._elem_attrs_hash.empty?) ||
                                 (@doc.external_subset && !@doc.external_subset._elem_attrs_hash.empty?)
        @can_merge_text = 1 if in_entity && wrapper._last_child && wrapper._last_child._node_type == XML::Node::TEXT_NODE

        parse_loop(wrapper, true)

        if !@halted && @depth > 1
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
          if !(b0 == 0x3C && in_len >= 4 && input.getbyte(1) == 0 && input.getbyte(2) == 0x3F && input.getbyte(3) == 0)
            enc = input.encoding
            if enc == Encoding::UTF_8 || enc == Encoding::US_ASCII
              decl_enc = (b0 == 60 && in_len > 10 && input.getbyte(1) == 63) ? sniff_xml_decl_encoding(input, 0) : nil
              if decl_enc.nil? || decl_enc.equal?("UTF-8") || (decl_enc.ascii_only? && (decl_enc.casecmp?("UTF-8") || decl_enc.casecmp?("UTF8")))
                @str = (enc == Encoding::UTF_8) ? input : input.dup.force_encoding(Encoding::UTF_8)
                @len = in_len
                @pos = 0
                @doc._encoding = decl_enc if decl_enc
                unless @str.valid_encoding?
                  record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
                  @scrubbed_offsets = {}
                  @str = Nokogiri::EncodingHandler.scrub_utf8_per_byte(@str, @scrubbed_offsets)
                  @len = @str.bytesize
                end
                return
              elsif !decl_enc.ascii_only?
                record_error("Invalid encoding name", level: 3, code: 81, domain: 8)
                s = (enc == Encoding::UTF_8) ? input : input.dup.force_encoding(Encoding::UTF_8)
                @str = if s.valid_encoding?
                  s
                else
                  @scrubbed_offsets = {}
                  Nokogiri::EncodingHandler.scrub_utf8_per_byte(s, @scrubbed_offsets)
                end
                @len = @str.bytesize
                @pos = 0
                return
              else
                @doc._encoding = decl_enc
                target = Nokogiri::EncodingHandler.resolve_encoding(decl_enc)
                if target.nil?
                  record_error("Unsupported encoding: #{decl_enc}", level: 3, code: 32, domain: 1)
                  target = Encoding::UTF_8
                end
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
                  @scrubbed_offsets = {}
                  s = Nokogiri::EncodingHandler.scrub_utf8_per_byte(s, @scrubbed_offsets)
                end
                @str = s
                @len = s.bytesize
                @pos = 0
                return
              elsif !decl_enc.ascii_only?
                record_error("Invalid encoding name", level: 3, code: 81, domain: 8)
                s = input.dup.force_encoding(Encoding::UTF_8)
                unless s.valid_encoding?
                  @scrubbed_offsets = {}
                  s = Nokogiri::EncodingHandler.scrub_utf8_per_byte(s, @scrubbed_offsets)
                end
                @str = s
                @len = s.bytesize
                @pos = 0
                return
              else
                @doc._encoding = decl_enc
                target = Nokogiri::EncodingHandler.resolve_encoding(decl_enc)
                if target.nil?
                  record_error("Unsupported encoding: #{decl_enc}", level: 3, code: 32, domain: 1)
                  target = Encoding::UTF_8
                end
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
        b3 = in_len > 3 ? input.getbyte(3) : -1

        has_explicit = !explicit_enc.nil? && !explicit_enc.empty?
        source_enc = nil
        if has_explicit
          @doc._encoding = explicit_enc.to_s
          source_enc = Nokogiri::EncodingHandler.resolve_encoding(explicit_enc)
        end

        detected_bom_enc = nil
        bom_skip = 0
        if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF
          if !has_explicit || source_enc == Encoding::UTF_8
            detected_bom_enc = Encoding::UTF_8
            bom_skip = 3
          end
        elsif b0 == 0xFF && b1 == 0xFE
          if in_len >= 4 && b2 == 0 && b3 == 0
            if !has_explicit || source_enc == Encoding::UTF_32LE || source_enc == Encoding::UTF_32
              detected_bom_enc = Encoding::UTF_32LE
              bom_skip = 4
            end
          elsif !has_explicit || source_enc == Encoding::UTF_16LE || source_enc == Encoding::UTF_16
            detected_bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && b1 == 0xFF
          if !has_explicit || source_enc == Encoding::UTF_16BE || source_enc == Encoding::UTF_16
            detected_bom_enc = Encoding::UTF_16BE
            bom_skip = 2
          end
        elsif b0 == 0 && b1 == 0 && in_len >= 4 && b2 == 0xFE && b3 == 0xFF
          if !has_explicit || source_enc == Encoding::UTF_32BE || source_enc == Encoding::UTF_32
            detected_bom_enc = Encoding::UTF_32BE
            bom_skip = 4
          end
        elsif !has_explicit && in_len >= 4 && b0 == 0x3C && b1 == 0x00 && b2 == 0x3F && b3 == 0x00
          detected_bom_enc = Encoding::UTF_16LE
        elsif !has_explicit && in_len >= 4 && b0 == 0x00 && b1 == 0x3C && b2 == 0x00 && b3 == 0x3F
          detected_bom_enc = Encoding::UTF_16BE
        end

        work = bom_skip > 0 ? input.byteslice(bom_skip, in_len - bom_skip) : input
        source_enc ||= detected_bom_enc if detected_bom_enc

        if source_enc && source_enc != Encoding::UTF_8
          utf8_str = transcode_to_utf8(work, source_enc)
          decl_enc = sniff_xml_decl_encoding(utf8_str, 0)
          if @doc._encoding.nil?
            if decl_enc
              if detected_bom_enc && (detected_bom_enc == Encoding::UTF_16LE || detected_bom_enc == Encoding::UTF_16BE) &&
                  !decl_enc.casecmp?("UTF-16") && !decl_enc.casecmp?("UTF-16LE") && !decl_enc.casecmp?("UTF-16BE")
                @doc._encoding = detected_bom_enc.name
              else
                @doc._encoding = decl_enc
              end
            elsif bom_skip > 0 && (detected_bom_enc == Encoding::UTF_16LE || detected_bom_enc == Encoding::UTF_16BE) &&
                utf8_str.bytesize > 13 && utf8_str.start_with?("<?xml") &&
                utf8_str.match?(/\A<\?xml[ \t\r\n]+version[ \t\r\n]*=[^"']/)
              @doc._encoding = detected_bom_enc.name
            end
          end
          @str = utf8_str
          @len = @str.bytesize
          @pos = 0
        else
          s = work.encoding == Encoding::UTF_8 ? work : work.b.dup.force_encoding(Encoding::UTF_8)
          unless has_explicit
            decl_enc = sniff_xml_decl_encoding(s, 0)
            if detected_bom_enc == Encoding::UTF_8 && decl_enc && !decl_enc.casecmp?("UTF-8") && !decl_enc.casecmp?("UTF8")
              @doc._encoding ||= "UTF-8"
            elsif decl_enc && !decl_enc.equal?("UTF-8") && !decl_enc.casecmp?("UTF-8") && !decl_enc.casecmp?("UTF8")
              @doc._encoding ||= decl_enc
              resolved = Nokogiri::EncodingHandler.resolve_encoding(decl_enc)
              s = transcode_to_utf8(work, resolved) if resolved
            else
              @doc._encoding ||= decl_enc if decl_enc
            end
          end
          unless s.valid_encoding?
            record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
            @scrubbed_offsets = {}
            s = Nokogiri::EncodingHandler.scrub_utf8_per_byte(s, @scrubbed_offsets)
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
          bytes.b.dup.force_encoding(source_enc)
        end
        if source_enc == Encoding::UTF_8
          unless s.valid_encoding?
            record_error("Invalid bytes in character encoding", level: 3, code: 81, domain: 8)
            @scrubbed_offsets = {}
            s = Nokogiri::EncodingHandler.scrub_utf8_per_byte(s, @scrubbed_offsets)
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

        close = str.byteindex("?>", offset + 6) || str.bytesize

        # Per XML 1.0 XMLDecl, VersionInfo MUST precede EncodingDecl
        p = offset + 6
        while p < close
          b = str.getbyte(p)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          p += 1
        end
        return nil unless p + 7 <= close &&
                          str.getbyte(p) == 118 && str.getbyte(p + 1) == 101 && str.getbyte(p + 2) == 114 &&
                          str.getbyte(p + 3) == 115 && str.getbyte(p + 4) == 105 && str.getbyte(p + 5) == 111 &&
                          str.getbyte(p + 6) == 110 # 'version'
        p += 7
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
        vq = str.getbyte(p)
        return nil unless vq == 34 || vq == 39
        p += 1
        vqend = str.byteindex(vq == 34 ? '"' : "'", p)
        return nil unless vqend && vqend < close
        p = vqend + 1

        ws_start = p
        while p < close
          b = str.getbyte(p)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          p += 1
        end
        return nil unless p > ws_start
        return nil unless p + 8 <= close &&
                          str.getbyte(p) == 101 && str.getbyte(p + 1) == 110 && str.getbyte(p + 2) == 99 &&
                          str.getbyte(p + 3) == 111 && str.getbyte(p + 4) == 100 && str.getbyte(p + 5) == 105 &&
                          str.getbyte(p + 6) == 110 && str.getbyte(p + 7) == 103 # 'encoding'
        p += 8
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

        @next_nl    = str.byteindex("\n") || len
        @next_amp   = str.byteindex("&")  || len
        @next_cr    = str.byteindex("\r") || len
        @next_tab   = str.byteindex("\t") || len
        @next_lt    = 0
        @next_cdend = @recover ? len : (str.byteindex("]]>") || len)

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
                    @next_nl = str.byteindex("\n", j + 1) || len
                  end
                  unless @noblanks
                    if @can_merge_text == 0
                      parent._link_xml_text_child(@doc, TAB_INDENT_STRINGS[j - pos - 1], start_line)
                    else
                      append_text_node(parent, TAB_INDENT_STRINGS[j - pos - 1], start_line)
                    end
                  end
                  next
                end
              else
                lim = pos + 33
                lim = len if lim > len
                while j + 3 < lim && str.getbyte(j) == 32 && str.getbyte(j + 1) == 32 && str.getbyte(j + 2) == 32 && str.getbyte(j + 3) == 32
                  j += 4
                end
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
                    @next_nl = str.byteindex("\n", j + 1) || len
                  end
                  unless @noblanks
                    if @can_merge_text == 0
                      parent._link_xml_text_child(@doc, indents[j - pos - 1], start_line)
                    else
                      append_text_node(parent, indents[j - pos - 1], start_line)
                    end
                  end
                  next
                end
              end
            elsif pos + 1 < len && str.getbyte(pos + 1) == 60 && @depth > 0 && b < 128 && !(b == 38 || b == 13 || b == 0) # 1-byte ASCII text before '<' (e.g. <quantity>2</quantity>)
              @pos = pos + 1
              unless @noblanks && (b == 32 || b == 9 || b == 10)
                advance_line_to(pos) if @next_nl < pos
                if @can_merge_text == 0
                  parent._link_xml_text_child(@doc, ASCII_CHARS[b], @line)
                else
                  append_text_node(parent, ASCII_CHARS[b], @line)
                end
              end
              next
            end

            # General text span: reuse cached @next_lt watermark from parse_start_tag_attrs when valid,
            # else leap directly to next '<' via SIMD memchr (`byteindex`)!
            text_end = @next_lt > pos ? @next_lt : (@next_lt = str.byteindex("<", pos) || len)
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
          if @depth == 0
            record_error(@has_root ? "Extra content at the end of the document" : "StartTag: invalid element name")
            @pos = pos + 9
            return
          end
          @pos = pos + 9
          parse_cdata(parent)
        elsif parent.equal?(@doc) && pos + 8 < len && str.getbyte(pos + 2) == 68 && # 'DOCTYPE'
              str.getbyte(pos + 3) == 79 && str.getbyte(pos + 4) == 67 &&
              str.getbyte(pos + 5) == 84 && str.getbyte(pos + 6) == 89 &&
              str.getbyte(pos + 7) == 80 && str.getbyte(pos + 8) == 69
          if @has_root || @doc.internal_subset
            record_error("Extra content at the end of the document")
            @pos = pos + 9
            return
          end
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
              @pos = @len
              return
            end
            break
          end
          i += 1
        end
        @pos = text_end
      end

      def emit_non_indent_text(parent, pos, text_end, text_len, start_line)
        str = @str
        # Fast path: when all 3 special-byte watermarks are already >= text_end (no '&', '\r', ']]>'),
        # skip all 6 redundant `< pos` / `< text_end` checks in one shot!
        if !@noblanks && text_end <= @next_amp && text_end <= @next_cr && text_end <= @next_cdend && !@has_nul && @can_merge_text == 0
          @pos = text_end
          raw = if text_len > 1
            str.byteslice(pos, text_len)
          else
            b0 = str.getbyte(pos)
            b0 < 128 ? ASCII_CHARS[b0] : str.byteslice(pos, 1)
          end
          parent._link_xml_text_child(@doc, raw, start_line)
          return
        end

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
        if @next_cdend < text_end
          @next_cdend = str.byteindex("]]>", pos) || len if @next_cdend < pos
          if @next_cdend < text_end
            @pos = @next_cdend
            record_error("Sequence ']]>' not allowed in content")
          end
        end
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
          if @has_nul && raw.byteindex("\0")
            record_error("PCDATA invalid Char value 0", level: 3)
            raw = raw.delete("\0")
            return if raw.empty?
          end
          if @can_merge_text == 0
            parent._link_xml_text_child(@doc, raw, start_line)
          else
            append_text_node(parent, raw, start_line)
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
        need_enc = @is_ascii == 0 && !out.ascii_only?
        out.force_encoding(Encoding::ASCII_8BIT) if need_enc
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
            elsif b0 == 35 # '#': numeric char ref (&#N; / &#xH;) in place — 0 extra allocations!
              semi = str.byteindex(";", ref_start + 1)
              if semi && semi < text_end
                delta = splice_char_ref(out, str, amp, ref_start + 1, semi, amp - start_pos - shrink, need_enc)
                if delta
                  need_enc = true if delta < 0
                  shrink += delta < 0 ? (-delta - 1) : delta
                  pos = semi + 1
                  amp = pos < text_end ? str.byteindex("&", pos) : nil
                  next
                end
              end
            end
          end

          # Cold path: custom/external entities, invalid numeric refs, or malformed '&'
          out.force_encoding(Encoding::UTF_8) if need_enc
          prefix = out.byteslice(0, amp - start_pos - shrink)
          emit_text_with_entities_slice_slow(parent, prefix, amp, amp, text_end, line)
          return
        end

        out.force_encoding(Encoding::UTF_8) if need_enc
        @next_amp = amp || (pos < text_end ? len : (@next_amp < text_end ? (str.byteindex("&", text_end) || len) : @next_amp))
        unless out.empty?
          if @can_merge_text == 0
            parent._link_xml_text_child(@doc, out, line)
          else
            append_text_node(parent, out, line)
          end
        end
      end

      # Splice a valid numeric char ref into `out` in place (0 heap allocs via @cp_buf).
      # Returns non-negative shrink delta if `need_enc` stays unchanged, negative `-(delta + 1)`
      # if `out` was switched to ASCII_8BIT (caller must set `need_enc = true`), or `nil` on invalid ref.
      def splice_char_ref(out, str, amp, num_start, semi, out_off, need_enc)
        cp = self.class._parse_char_ref(str, num_start, semi)
        return nil unless cp && self.class._valid_xml_char?(cp)
        rlen = semi - amp + 1
        if cp < 128
          out.bytesplice(out_off, rlen, ASCII_CHARS[cp])
          return rlen - 1
        end
        switched = false
        unless need_enc
          out.force_encoding(Encoding::ASCII_8BIT)
          switched = true
        end
        cb = @cp_buf
        if cp < 0x800
          cb.setbyte(0, 0xC0 | (cp >> 6))
          cb.setbyte(1, 0x80 | (cp & 0x3F))
          clen = 2
        elsif cp < 0x10000
          cb.setbyte(0, 0xE0 | (cp >> 12))
          cb.setbyte(1, 0x80 | ((cp >> 6) & 0x3F))
          cb.setbyte(2, 0x80 | (cp & 0x3F))
          clen = 3
        else
          cb.setbyte(0, 0xF0 | (cp >> 18))
          cb.setbyte(1, 0x80 | ((cp >> 12) & 0x3F))
          cb.setbyte(2, 0x80 | ((cp >> 6) & 0x3F))
          cb.setbyte(3, 0x80 | (cp & 0x3F))
          clen = 4
        end
        if BYTESPLICE_SOURCE_RANGE
          out.bytesplice(out_off, rlen, cb, 0, clen)
        else
          out.bytesplice(out_off, rlen, cb.byteslice(0, clen))
        end
        delta = rlen - clen
        switched ? -(delta + 1) : delta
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
          if semi && semi < text_end && semi > amp + 1
            ref_start = amp + 1
            ref_len = semi - ref_start
            if str.getbyte(ref_start) == 35 # '#'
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

            if ref_len > 0 && valid_entity_ref_name?(str, ref_start, semi)
              name = str.byteslice(ref_start, ref_len)
              if entities && (decl = entities[name])
                if decl.entity_type == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
                  record_error("Entity reference to unparsed entity #{name}")
                elsif @noent
                  buf = expand_entity_in_text(parent, buf, name, decl, line)
                else
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  if @doc._standalone == "yes" &&
                     @doc.external_subset&._has_entity?(name) &&
                     !@doc.internal_subset&._has_entity?(name)
                    record_error("Entity(#{name}) document marked standalone but requires external subset")
                  elsif @active_entities && @active_entities[name]
                    record_error("Detected an entity reference loop")
                  else
                    if !@recover && decl.content && decl.content.byteindex("<")
                      validate_entity_well_balanced(name, decl.content, parent)
                    end
                    resolved = decl.content ? resolve_entity_preview(name, decl.content) : nil
                    parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, resolved, line))
                  end
                end
                pos = semi + 1
                amp = pos < text_end ? str.byteindex("&", pos) : nil
                next
              else
                record_error("Entity '#{name}' not defined", level: (@has_unloaded_ext_dtd || ((@has_ext_dtd_decl || @has_pe_ref) && @doc._standalone != "yes")) ? (@dtdvalid ? 2 : 1) : 3)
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
          if semi && semi > amp + 1
            ref_start = amp + 1
            ref_len = semi - ref_start
            if raw.getbyte(ref_start) == 35 # '#'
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

            if ref_len > 0 && valid_entity_ref_name?(raw, ref_start, semi)
              name = raw.byteslice(ref_start, ref_len)
              if entities && (decl = entities[name])
                if decl.entity_type == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
                  record_error("Entity reference to unparsed entity #{name}")
                elsif @noent
                  buf = expand_entity_in_text(parent, buf, name, decl, line)
                else
                  unless buf.empty?
                    append_text_node(parent, buf, line)
                    buf = +""
                  end
                  if @doc._standalone == "yes" &&
                     @doc.external_subset&._has_entity?(name) &&
                     !@doc.internal_subset&._has_entity?(name)
                    record_error("Entity(#{name}) document marked standalone but requires external subset")
                  elsif @active_entities && @active_entities[name]
                    record_error("Detected an entity reference loop")
                  else
                    if !@recover && decl.content && decl.content.byteindex("<")
                      validate_entity_well_balanced(name, decl.content, parent)
                    end
                    resolved = decl.content ? resolve_entity_preview(name, decl.content) : nil
                    parent._append_child_fast(XML::EntityReference._fast_new(@doc, name, resolved, line))
                  end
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

      def valid_entity_ref_name?(str, start_pos, end_pos)
        return false if start_pos >= end_pos
        b0 = str.getbyte(start_pos)
        return false unless (b0 >= 97 && b0 <= 122) || (b0 >= 65 && b0 <= 90) || b0 == 95 || b0 == 58 || b0 >= 128
        i = start_pos + 1
        while i < end_pos
          b = str.getbyte(i)
          return false unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 95 || b == 45 || b == 46 || b == 58 || b >= 128
          i += 1
        end
        true
      end

      def entity_error_callback
        @entity_err_cb ||= lambda { |msg, lvl = 3| record_error(msg, level: lvl) }
      end

      def active_entities_map
        @active_entities ||= {}
      end

      def entity_stats_pair
        @entity_stats ||= [0, [@doc._source_bytesize, @len, 1].max]
      end

      def check_entity_amplification!(added_bytes)
        stats = entity_stats_pair
        stats[0] += added_bytes + 20
        if !@huge && stats[0] > 1_000_000 && stats[0] > stats[1] * 5
          record_error("Maximum entity amplification factor exceeded, see xmlCtxtSetMaxAmplification.")
          return true
        end
        false
      end

      def resolve_entity_preview(name, content)
        return content if content.byteindex("<![CDATA[")
        active = active_entities_map
        active[name] = true
        begin
          self.class._decode_entities_into(content, @doc, true, entity_error_callback, 1, active, entity_stats_pair, @huge, @has_unloaded_ext_dtd, false)
        ensure
          active.delete(name)
        end
      end

      def validate_entity_well_balanced(name, content, parent)
        active = active_entities_map
        return if active[name]
        active[name] = true
        scratch = XML::Element._fast_new(@doc, "__ent_check__", 0)
        begin
          sub = self.class.new(@doc, content, @url, nil, @options)
          sub.parse_fragment_into(scratch, parent, active_entities: active, entity_stats: entity_stats_pair, in_entity: true)
        ensure
          active.delete(name)
        end
      end

      def expand_entity_in_text(parent, buf, name, decl, line)
        if @doc._standalone == "yes" &&
           @doc.external_subset&._has_entity?(name) &&
           !@doc.internal_subset&._has_entity?(name)
          record_error("Entity(#{name}) document marked standalone but requires external subset")
          return buf
        end
        active = active_entities_map
        if active[name]
          record_error("Detected an entity reference loop")
          return buf
        end

        if decl.content
          raw_ent = decl.content
          return buf if check_entity_amplification!(raw_ent.bytesize)
          active[name] = true
          begin
            if raw_ent.byteindex("<")
              unless buf.empty?
                append_text_node(parent, buf, line)
                buf = +""
              end
              sub = self.class.new(@doc, raw_ent, @url, nil, @options)
              sub.parse_fragment_into(parent, parent, active_entities: active, entity_stats: entity_stats_pair, in_entity: true)
              @can_merge_text = 1
            else
              expanded = if raw_ent.byteindex("&")
                self.class._decode_entities_into(raw_ent, @doc, true, entity_error_callback, 1, active, entity_stats_pair, @huge, @has_unloaded_ext_dtd, false)
              else
                raw_ent
              end
              if expanded.byteindex("\r")
                expanded = expanded.gsub("\r\n", "\n")
                expanded.tr!("\r", "\n")
              end
              buf << expanded
            end
          ensure
            active.delete(name)
          end
          buf
        elsif decl.system_id && !decl.system_id.empty?
          unless buf.empty?
            append_text_node(parent, buf, line)
            buf = +""
          end
          expand_external_entity(parent, name, decl, line)
          @can_merge_text = 1
          buf
        else
          buf
        end
      end

      # Scan an XML Name with compact split <=7 / 8..14 ASCII loops (one shared return path per
      # bucket = minimal spills + zero off/colon overhead on lowercase a-z + instant terminator exit).
      def scan_name
        str = @str
        len = str.bytesize
        pos = @pos
        return nil if pos >= len

        b0 = str.getbyte(pos)
        if b0 >= 128
          return scan_name_utf8(str, pos, len)
        end
        unless (b0 >= 97 && b0 <= 122) || (b0 >= 65 && b0 <= 90) || b0 == 95 || b0 == 58
          return nil
        end

        start = pos
        key1 = 256 | b0
        colon = b0 == 58 ? 0 : -1
        pos += 1

        lim7 = start + 7
        lim7 = len if lim7 > len
        while pos < lim7
          b = str.getbyte(pos)
          if b >= 97 && b <= 122
            key1 = (key1 << 8) | b
          elsif b == 32 || b == 62 || b == 61 || b == 47
            break
          elsif (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 45 || b == 95 || b == 46
            key1 = (key1 << 8) | b
          elsif b == 58
            colon = pos - start if colon < 0
            key1 = (key1 << 8) | b
          elsif b >= 128
            return scan_name_utf8_cont(str, start, pos, len, colon)
          else
            break
          end
          pos += 1
        end

        if pos < lim7 || pos >= len || (b = str.getbyte(pos)) == 32 || b == 62 || b == 61 || b == 47
          @pos = pos
          @last_colon = colon
          slot = (key1 ^ (key1 >> 10) ^ (key1 >> 20) ^ (key1 >> 30)) & 1023
          return @name1_v[slot] if @name1_k[slot] == key1
          return intern_name1(slot, key1, start, pos - start)
        end

        key2 = 1
        lim14 = start + 14
        lim14 = len if lim14 > len
        while pos < lim14
          b = str.getbyte(pos)
          if b >= 97 && b <= 122
            key2 = (key2 << 8) | b
          elsif b == 32 || b == 62 || b == 61 || b == 47
            break
          elsif (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 45 || b == 95 || b == 46
            key2 = (key2 << 8) | b
          elsif b == 58
            colon = pos - start if colon < 0
            key2 = (key2 << 8) | b
          elsif b >= 128
            return scan_name_utf8_cont(str, start, pos, len, colon)
          else
            break
          end
          pos += 1
        end

        nlen = pos - start
        if nlen <= 7
          @pos = pos
          @last_colon = colon
          slot = (key1 ^ (key1 >> 10) ^ (key1 >> 20) ^ (key1 >> 30)) & 1023
          return @name1_v[slot] if @name1_k[slot] == key1
          return intern_name1(slot, key1, start, nlen)
        end

        if pos < lim14 || pos >= len || (b = str.getbyte(pos)) == 32 || b == 62 || b == 61 || b == 47
          @pos = pos
          @last_colon = colon
          h = key1 ^ (key2 >> 3) ^ (key2 >> 17)
          slot = (h ^ (h >> 10) ^ (h >> 20) ^ (h >> 30)) & 1023
          return @name2_v[slot] if @name2_k1[slot] == key1 && @name2_k2[slot] == key2
          return intern_name2(slot, key1, key2, start, nlen)
        end

        scan_name_long(str, start, pos, len, colon, key1, key2)
      end

      def scan_name_long(str, start, pos, len, colon, key1, key2)
        key3 = 1
        lim21 = start + 21
        lim21 = len if lim21 > len
        while pos < lim21
          b = str.getbyte(pos)
          unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46
            return scan_name_utf8_cont(str, start, pos, len, colon) if b >= 128
            break
          end
          colon = pos - start if b == 58 && colon < 0
          key3 = (key3 << 8) | b
          pos += 1
        end
        while pos < len
          b = str.getbyte(pos)
          unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46
            return scan_name_utf8_cont(str, start, pos, len, colon) if b >= 128
            break
          end
          colon = pos - start if b == 58 && colon < 0
          pos += 1
        end
        @pos = pos
        @last_colon = colon
        nlen = pos - start
        if nlen == 14
          h = key1 ^ (key2 >> 3) ^ (key2 >> 17)
          slot = (h ^ (h >> 10) ^ (h >> 20) ^ (h >> 30)) & 1023
          return @name2_v[slot] if @name2_k1[slot] == key1 && @name2_k2[slot] == key2
          intern_name2(slot, key1, key2, start, 14)
        elsif nlen <= 21
          h = key1 ^ (key2 >> 3) ^ (key3 >> 5) ^ (key3 >> 17)
          slot = (h ^ (h >> 9) ^ (h >> 18) ^ (h >> 27)) & 511
          return @name3_v[slot] if @name3_k1[slot] == key1 && @name3_k2[slot] == key2 && @name3_k3[slot] == key3
          intern_name3(slot, key1, key2, key3, start, nlen)
        else
          -str.byteslice(start, nlen)
        end
      end

      def intern_name3(slot, key1, key2, key3, start, nlen)
        name3_hash = @cache.name3_hash
        k = key1 ^ (key2 >> 7) ^ (key3 >> 13)
        sub = name3_hash[k]
        name = nil
        if sub
          i = 0
          slen = sub.length
          while i < slen
            if sub[i] == key1 && sub[i + 1] == key2 && sub[i + 2] == key3
              name = sub[i + 3]
              break
            end
            i += 4
          end
        end
        unless name
          name = -@str.byteslice(start, nlen)
          if name3_hash.size < 2048
            sub ||= (name3_hash[k] = [])
            sub.push(key1, key2, key3, name) if sub.length < 32
          end
        end
        @name3_k1[slot] = key1
        @name3_k2[slot] = key2
        @name3_k3[slot] = key3
        @name3_v[slot]  = name
        name
      end

      def scan_name_utf8(str, start, len)
        return nil if @scrubbed_offsets && @scrubbed_offsets[start]
        cp, clen = decode_utf8_cp(str, start, len)
        return nil unless cp && valid_name_start_cp?(cp)
        scan_name_utf8_cont(str, start, start + clen, len, -1)
      end

      def scan_name_utf8_cont(str, start, pos, len, colon)
        while pos < len
          b = str.getbyte(pos)
          if b < 128
            unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46
              break
            end
            colon = pos - start if b == 58 && colon < 0
            pos += 1
          else
            break if @scrubbed_offsets && @scrubbed_offsets[pos]
            cp, clen = decode_utf8_cp(str, pos, len)
            break unless cp && valid_name_char_cp?(cp)
            pos += clen
          end
        end
        @pos = pos
        @last_colon = colon
        nlen = pos - start
        nlen > 0 ? -str.byteslice(start, nlen) : nil
      end

      def decode_utf8_cp(str, pos, len)
        b0 = str.getbyte(pos)
        if b0 < 0x80
          return [b0, 1]
        elsif b0 >= 0xC2 && b0 <= 0xDF
          return nil if pos + 1 >= len
          b1 = str.getbyte(pos + 1)
          return nil unless (b1 & 0xC0) == 0x80
          return [((b0 & 0x1F) << 6) | (b1 & 0x3F), 2]
        elsif b0 >= 0xE0 && b0 <= 0xEF
          return nil if pos + 2 >= len
          b1 = str.getbyte(pos + 1)
          b2 = str.getbyte(pos + 2)
          return nil unless (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80
          cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
          return nil if cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)
          return [cp, 3]
        elsif b0 >= 0xF0 && b0 <= 0xF4
          return nil if pos + 3 >= len
          b1 = str.getbyte(pos + 1)
          b2 = str.getbyte(pos + 2)
          b3 = str.getbyte(pos + 3)
          return nil unless (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80
          cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F)
          return nil if cp < 0x10000 || cp > 0x10FFFF
          return [cp, 4]
        end
        nil
      end

      def cp_in_sorted_ranges?(cp, ranges)
        lo = 0
        hi = (ranges.length >> 1) - 1
        while lo <= hi
          mid = (lo + hi) >> 1
          idx = mid << 1
          r_lo = ranges[idx]
          if cp < r_lo
            hi = mid - 1
          elsif cp > ranges[idx + 1]
            lo = mid + 1
          else
            return true
          end
        end
        false
      end

      def valid_name_start_cp?(cp)
        return cp_in_sorted_ranges?(cp, OLD10_START_RANGES) if @old10

        (cp >= 0xC0 && cp <= 0xD6) ||
          (cp >= 0xD8 && cp <= 0xF6) ||
          (cp >= 0xF8 && cp <= 0x2FF) ||
          (cp >= 0x370 && cp <= 0x37D) ||
          (cp >= 0x37F && cp <= 0x1FFF) ||
          (cp >= 0x200C && cp <= 0x200D) ||
          (cp >= 0x2070 && cp <= 0x218F) ||
          (cp >= 0x2C00 && cp <= 0x2FEF) ||
          (cp >= 0x3001 && cp <= 0xD7FF) ||
          (cp >= 0xF900 && cp <= 0xFDCF) ||
          (cp >= 0xFDF0 && cp <= 0xFFFD) ||
          (cp >= 0x10000 && cp <= 0xEFFFF)
      end

      def valid_name_char_cp?(cp)
        return cp_in_sorted_ranges?(cp, OLD10_CHAR_RANGES) if @old10

        valid_name_start_cp?(cp) ||
          cp == 0xB7 ||
          (cp >= 0x0300 && cp <= 0x036F) ||
          (cp >= 0x203F && cp <= 0x2040)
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

      XML_NS_URI   = "http://www.w3.org/XML/1998/namespace"
      XMLNS_NS_URI = "http://www.w3.org/2000/xmlns/"

      def valid_qname_split?(qname, colon)
        return false if colon <= 0
        qlen = qname.bytesize
        return false if colon + 1 >= qlen
        return false if qname.byteindex(":", colon + 1)
        b_loc = qname.getbyte(colon + 1)
        if b_loc < 128
          (b_loc >= 97 && b_loc <= 122) || (b_loc >= 65 && b_loc <= 90) || b_loc == 95
        else
          cp, _ = decode_utf8_cp(qname, colon + 1, qlen)
          cp ? valid_name_start_cp?(cp) : false
        end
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

        depth = @depth
        if depth == 0
          if @has_root
            record_error("Extra content at the end of the document")
            @pos = len
            return parent
          end
          @has_root = true
        elsif depth >= @max_depth
          @halted = true
          record_error("Excessive depth in document: #{@max_depth}, use XML_PARSE_HUGE option", level: 3, code: 114, domain: 1)
          @pos = len
          return parent
        end

        pos = @pos
        if !@has_dtd_attrs && pos < len && str.getbyte(pos) == 62 # '>' (attribute-less fast path!)
          @pos = pos + 1
          if qcolon < 0
            elem_local = qname
            elem_ns    = @default_ns
          elsif valid_qname_split?(qname, qcolon)
            qslot = split_qname(qname, qcolon)
            elem_prefix = @qname_prefs[qslot]
            elem_local  = @qname_locals[qslot]
            elem_ns = @last_ns_prefix.equal?(elem_prefix) ? @last_ns_obj : lookup_active_ns_cached(elem_prefix)
            if elem_ns.nil?
              record_error("Namespace prefix #{elem_prefix} on #{elem_local} is not defined", level: 2, domain: 3)
              elem_local = qname
            end
          else
            record_error("Failed to parse QName '#{qname}'", level: 2, domain: 3)
            elem_local = qname
            elem_ns = nil
          end
          elem_ns = nil if elem_ns && !elem_ns.prefix && elem_ns.href.empty?

          new_depth = depth + 1
          if depth > 0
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

      # Fast straight-line 1-attribute path (handles 45%–83% of all attributed elements with
      # zero loop overhead and ~1,500 insns instead of 10,800!), seamlessly handing off 2+ attrs
      # (with attr 0 already parsed!) or cold cases (DTD/xmlns/prefixed/root) to _multi.
      def parse_start_tag_attrs(parent, qname, qcolon, start_line)
        str = @str
        len = str.bytesize
        tag_attr_start = @pos
        depth = @depth

        if !@has_dtd_attrs && qcolon < 0 && depth > 0 && tag_attr_start < len && str.getbyte(tag_attr_start) == 32
          p1 = tag_attr_start + 1
          if p1 < len
            b1 = str.getbyte(p1)
            if (b1 >= 97 && b1 <= 122) || (b1 >= 65 && b1 <= 90) || b1 == 95
              @pos = p1
              a0 = scan_name
              if a0 && @last_colon < 0 && !a0.equal?("xmlns")
                pos = @pos
                if pos + 1 < len && str.getbyte(pos) == 61 # '='
                  quote = str.getbyte(pos + 1)
                  if quote == 34 || quote == 39 # '"' or "'"
                    vstart = pos + 2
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
                      if vb == 38 || vb == 60 || vb == 10 || vb == 13 || vb == 9
                        found_q = -2
                        break
                      end
                      break if vb >= 128
                      pk1 = (pk1 << 8) | vb
                      vj += 1
                    end

                    if found_q >= 0
                      @pos = found_q + 1
                      vlen = found_q - vstart
                      if vlen == 0
                        v0 = ""
                      elsif vlen == 1
                        v0 = ASCII_CHARS[pk1 & 255]
                      else
                        vslot = (pk1 ^ (pk1 >> 10) ^ (pk1 >> 20) ^ (pk1 >> 30)) & 1023
                        if @val7_k[vslot] == pk1
                          v0 = @val7_s[vslot]
                        else
                          v0 = str.byteslice(vstart, vlen).freeze
                          @val7_k[vslot] = pk1
                          @val7_s[vslot] = v0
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
                        v0 = normalize_attr_value(str.byteslice(vstart, qend - vstart))
                      else
                        unless @recover
                          @next_lt = str.byteindex("<", vj) || len if @next_lt < vj
                          if @next_lt < qend
                            record_error("Unescaped '<' not allowed in attributes values")
                          end
                        end
                        if qend <= @next_amp && qend <= @next_nl && qend <= @next_cr && qend <= @next_tab
                          v0 = str.byteslice(vstart, qend - vstart)
                        else
                          @next_amp = str.byteindex("&", vj) || len if @next_amp < vj
                          @next_cr  = str.byteindex("\r", vj) || len if @next_cr < vj
                          @next_tab = str.byteindex("\t", vj) || len if @next_tab < vj
                          advance_line_to(vj) if @next_nl < vj
                          if @next_amp < qend || @next_nl < qend || @next_cr < qend || @next_tab < qend
                            if @next_amp < qend && @next_nl >= qend && @next_cr >= qend && @next_tab >= qend
                              v0 = decode_attr_entities_inplace(str, vstart, qend, @next_amp)
                            else
                              v0 = normalize_attr_value(str.byteslice(vstart, qend - vstart))
                            end
                          else
                            v0 = str.byteslice(vstart, qend - vstart)
                          end
                        end
                      end
                    end

                    epos = @pos
                    if !@last_raw_attr_val && epos < len
                      nb = str.getbyte(epos)
                      if nb == 62 # '>' -> 1-attr open tag!
                        @pos = epos + 1
                        elem_ns = @default_ns
                        elem_ns = nil if elem_ns && !elem_ns.prefix && elem_ns.href.empty?
                        elem = parent._link_xml_elem_child(@doc, qname, [a0, v0, nil, nil], elem_ns, nil, start_line)
                        new_depth = depth + 1
                        @depth = new_depth
                        @elem_stack[new_depth]  = elem
                        @qname_stack[new_depth] = qname
                        return elem
                      elsif nb == 47 && epos + 1 < len && str.getbyte(epos + 1) == 62 # '/>' -> 1-attr self-closing!
                        @pos = epos + 2
                        elem_ns = @default_ns
                        elem_ns = nil if elem_ns && !elem_ns.prefix && elem_ns.href.empty?
                        parent._link_xml_elem_child(@doc, qname, [a0, v0, nil, nil], elem_ns, nil, start_line)
                        return parent
                      elsif nb == 32 && epos + 2 < len && str.getbyte(epos + 1) == 47 && str.getbyte(epos + 2) == 62 # ' />' -> 1-attr self-closing!
                        @pos = epos + 3
                        elem_ns = @default_ns
                        elem_ns = nil if elem_ns && !elem_ns.prefix && elem_ns.href.empty?
                        parent._link_xml_elem_child(@doc, qname, [a0, v0, nil, nil], elem_ns, nil, start_line)
                        return parent
                      end
                    end

                    return parse_start_tag_attrs_multi(parent, qname, qcolon, start_line, a0, v0)
                  end
                end
              end
              @pos = tag_attr_start
            end
          end
        end

        parse_start_tag_attrs_multi(parent, qname, qcolon, start_line, nil, nil)
      end

      def parse_start_tag_attrs_multi(parent, qname, qcolon, start_line, init_a0, init_v0)
        str = @str
        len = str.bytesize
        attrs_arr = nil
        if init_a0
          ac = 1
          a0 = init_a0; v0 = init_v0; ns0 = nil
          if @last_raw_attr_val
            raw_entity_attrs = [0, @last_raw_attr_val]
            @last_raw_attr_val = nil
          else
            raw_entity_attrs = nil
          end
        else
          ac = 0
          a0 = nil; v0 = nil; ns0 = nil
          raw_entity_attrs = nil
        end
        a1 = nil; v1 = nil; ns1 = nil
        a2 = nil; v2 = nil; ns2 = nil
        elem_ns_defs = nil
        self_closing = false
        ns_pushed = 0
        has_prefixed_attr = false
        has_unresolved_attr = false
        depth = @depth
        new_depth = depth + 1
        seen_xmlns = nil
        elem_dtd_attrs = @has_dtd_attrs ? lookup_dtd_attr_decls(qname) : nil
        seen_explicit_attrs = elem_dtd_attrs ? {} : nil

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

          record_error("attributes construct error") unless ws_seen

          attr_qname = scan_name
          unless attr_qname
            record_error("error parsing attribute name")
            self_closing = true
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
            if pos >= len || !(str.getbyte(pos) == 61)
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
              if vb == 38 || vb == 60 || vb == 10 || vb == 13 || vb == 9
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
                unless @recover
                  @next_lt = str.byteindex("<", vj) || len if @next_lt < vj
                  if @next_lt < qend
                    record_error("Unescaped '<' not allowed in attributes values")
                  end
                end
                if qend <= @next_amp && qend <= @next_nl && qend <= @next_cr && qend <= @next_tab
                  val = str.byteslice(vstart, qend - vstart)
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
            end
          else
            val = recover_unquoted_attr_val(pos)
          end

          if elem_dtd_attrs
            val = apply_dtd_attr_normalization(elem_dtd_attrs, seen_explicit_attrs, qname, attr_qname, val)
          end

          # Fast xmlns check: byte(0)=='x' && byte(1)=='m' immediately rejects xlink:href in 2 cycles!
          if attr_qname.getbyte(0) == 120 && attr_qname.bytesize >= 5 && attr_qname.getbyte(1) == 109 &&
              (attr_qname.equal?("xmlns") || attr_qname.start_with?("xmlns:"))
            @last_raw_attr_val = nil if @last_raw_attr_val
            if seen_xmlns && seen_xmlns[attr_qname]
              record_error("Attribute #{attr_qname} redefined", level: 3)
              next
            end
            (seen_xmlns ||= {})[attr_qname] = true
            if attr_qname.bytesize > 5 && !valid_qname_split?(attr_qname, 5)
              record_error("Failed to parse QName '#{attr_qname}'", level: 2, domain: 3)
              an = attr_qname
              ans = nil
            else
              ns_obj = push_xmlns_decl(attr_qname, val, new_depth)
              if ns_obj
                (elem_ns_defs ||= []) << ns_obj
                ns_pushed += 1
              end
              next
            end
          elsif acolon < 0
            an = attr_qname
            ans = nil
          elsif !valid_qname_split?(attr_qname, acolon)
            record_error("Failed to parse QName '#{attr_qname}'", level: 2, domain: 3)
            an = attr_qname
            ans = nil
            @last_raw_attr_val = nil if @last_raw_attr_val
          else
            has_prefixed_attr = true
            qslot = split_qname(attr_qname, acolon)
            aprefix = @qname_prefs[qslot]
            alocal  = @qname_locals[qslot]
            ans = @last_ns_prefix.equal?(aprefix) ? @last_ns_obj : lookup_active_ns_cached(aprefix)
            if ans
              an = alocal
            else
              has_unresolved_attr = true
              an = attr_qname
            end
          end

          if @last_raw_attr_val
            (raw_entity_attrs ||= []).push(ac * 4, @last_raw_attr_val)
            @last_raw_attr_val = nil
          end

          if ac == 0
            a0 = an; v0 = val; ns0 = ans; ac = 1
          elsif ac == 1
            a1 = an; v1 = val; ns1 = ans; ac = 2
          elsif ac == 2
            a2 = an; v2 = val; ns2 = ans; ac = 3
          elsif ac == 3
            attrs_arr = [a0, v0, ns0, nil, a1, v1, ns1, nil, a2, v2, ns2, nil, an, val, ans, nil]
            ac = 4
          else
            attrs_arr.push(an, val, ans, nil)
            ac += 1
          end
        end

        if ac == 1
          attrs_arr = [a0, v0, ns0, nil]
        elsif ac == 2
          attrs_arr = [a0, v0, ns0, nil, a1, v1, ns1, nil]
        elsif ac == 3
          attrs_arr = [a0, v0, ns0, nil, a1, v1, ns1, nil, a2, v2, ns2, nil]
        end

        # Apply DTD-declared default xmlns / xmlns:* (always) and default attributes (when DTDATTR/DTDVALID)
        if elem_dtd_attrs
          attrs_arr, elem_ns_defs, ns_pushed, has_prefixed_attr, has_unresolved_attr =
            apply_dtd_default_attrs(
              elem_dtd_attrs, seen_explicit_attrs, seen_xmlns, qname, new_depth,
              attrs_arr, elem_ns_defs, ns_pushed, has_prefixed_attr, has_unresolved_attr
            )
        end

        # Resolve element QName
        if qcolon < 0
          elem_local = qname
          elem_ns    = @default_ns
        elsif valid_qname_split?(qname, qcolon)
          qslot = split_qname(qname, qcolon)
          elem_prefix = @qname_prefs[qslot]
          elem_local  = @qname_locals[qslot]
          elem_ns = @last_ns_prefix.equal?(elem_prefix) ? @last_ns_obj : lookup_active_ns_cached(elem_prefix)
          if elem_ns.nil?
            record_error("Namespace prefix #{elem_prefix} on #{elem_local} is not defined", level: 2, domain: 3)
            elem_local = qname
          end
        else
          record_error("Failed to parse QName '#{qname}'", level: 2, domain: 3)
          elem_local = qname
          elem_ns = nil
        end
        elem_ns = nil if elem_ns && !elem_ns.prefix && elem_ns.href.empty?

        if attrs_arr
          if has_unresolved_attr || (ns_pushed > 0 && has_prefixed_attr)
            resolve_deferred_attr_namespaces(attrs_arr, elem_local)
          end
          alen = attrs_arr.length
          if alen > 4
            if !elem_dtd_attrs && alen == 16
              n0 = attrs_arr[0]; n1 = attrs_arr[4]; n2 = attrs_arr[8]; n3 = attrs_arr[12]
              if n0.equal?(n1) || n0.equal?(n2) || n0.equal?(n3) || n1.equal?(n2) || n1.equal?(n3) || n2.equal?(n3)
                check_duplicate_attrs(attrs_arr, 16)
              end
            elsif !elem_dtd_attrs && alen == 8
              check_duplicate_attrs(attrs_arr, 8) if attrs_arr[0].equal?(attrs_arr[4])
            else
              check_duplicate_attrs(attrs_arr, alen)
            end
          end
        end

        if depth > 0
          elem = parent._link_xml_elem_child(@doc, elem_local, attrs_arr, elem_ns, elem_ns_defs, start_line)
        else
          elem = XML::Element._fast_new(@doc, elem_local, start_line)
          elem._attrs     = attrs_arr if attrs_arr
          elem._namespace = elem_ns if elem_ns
          elem._ns_defs   = elem_ns_defs if elem_ns_defs
          @doc._append_child_fast(elem)
        end

        apply_raw_entity_attrs(elem, attrs_arr, raw_entity_attrs) if raw_entity_attrs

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

      def apply_dtd_attr_normalization(elem_dtd_attrs, seen_explicit_attrs, qname, attr_qname, val)
        seen_explicit_attrs[attr_qname] = true
        adecl = elem_dtd_attrs[attr_qname]
        if adecl && !(adecl.attribute_type == XML::AttributeDecl::CDATA)
          orig_val = val
          if !@noent && @last_raw_attr_val
            @last_raw_attr_val = collapse_xml_spaces(@last_raw_attr_val)
            val = self.class._decode_entities_into(@last_raw_attr_val, @doc, true, entity_error_callback, 0, active_entities_map, entity_stats_pair, @huge, @has_unloaded_ext_dtd, true)
          else
            val = collapse_xml_spaces(val)
          end
          if @dtdvalid && @doc._standalone == "yes" && val != orig_val &&
             attr_decl_from_external?(qname, attr_qname)
            record_error("standalone: normalization of attribute #{attr_qname} on #{qname} by external subset declaration", level: 2, code: 526, domain: 23)
          end
        end
        val
      end

      def apply_dtd_default_attrs(elem_dtd_attrs, seen_explicit_attrs, seen_xmlns, qname, new_depth, attrs_arr, elem_ns_defs, ns_pushed, has_prefixed_attr, has_unresolved_attr)
        elem_dtd_attrs.each do |aname, adecl|
          next if seen_explicit_attrs[aname]
          dval = adecl.default
          next if dval.nil?

          # Guard against quadratic default-attribute amplification (e.g. test/errors/quadratic-defattr.xml)
          check_entity_amplification!(aname.bytesize + dval.bytesize + 4)

          if @dtdvalid && @doc._standalone == "yes" && attr_decl_from_external?(qname, aname)
            record_error("standalone: attribute #{aname} on #{qname} defaulted from external subset", level: 2, code: 524, domain: 23)
          end

          if aname == "xmlns" || aname.start_with?("xmlns:")
            if !(seen_xmlns && seen_xmlns[aname])
              (seen_xmlns ||= {})[aname] = true
              if aname.bytesize == 5 || valid_qname_split?(aname, 5)
                ns_obj = push_xmlns_decl(aname, dval, new_depth)
                if ns_obj
                  (elem_ns_defs ||= []) << ns_obj
                  ns_pushed += 1
                end
              end
            end
          elsif @dtdattr
            dcolon = aname.byteindex(":")
            if dcolon.nil?
              if attrs_arr
                attrs_arr.push(aname, dval, nil, nil)
              else
                attrs_arr = [aname, dval, nil, nil]
              end
            elsif valid_qname_split?(aname, dcolon)
              has_prefixed_attr = true
              qslot = split_qname(aname, dcolon)
              aprefix = @qname_prefs[qslot]
              alocal  = @qname_locals[qslot]
              ans = @last_ns_prefix.equal?(aprefix) ? @last_ns_obj : lookup_active_ns_cached(aprefix)
              if ans
                if attrs_arr
                  attrs_arr.push(alocal, dval, ans, nil)
                else
                  attrs_arr = [alocal, dval, ans, nil]
                end
              else
                has_unresolved_attr = true
                if attrs_arr
                  attrs_arr.push(aname, dval, nil, nil)
                else
                  attrs_arr = [aname, dval, nil, nil]
                end
              end
            end
          end
        end
        [attrs_arr, elem_ns_defs, ns_pushed, has_prefixed_attr, has_unresolved_attr]
      end

      def apply_raw_entity_attrs(elem, attrs_arr, raw_entity_attrs)
        ri = 0
        rlen = raw_entity_attrs.length
        while ri < rlen
          aidx = raw_entity_attrs[ri]
          ans_obj = attrs_arr[aidx + 2]
          @doc._set_attr_raw_value(elem, attrs_arr[aidx], ans_obj ? ans_obj.href : nil, raw_entity_attrs[ri + 1])
          ri += 2
        end
      end

      def collapse_xml_spaces(val)
        len = val.bytesize
        return val if len == 0
        # Strip leading & trailing ASCII space (0x20) and collapse internal runs of 0x20 to single 0x20.
        # Does NOT touch \r, \n, \t that survived from numeric character references (XML 1.0 §3.3.3).
        s = 0
        s += 1 while s < len && val.getbyte(s) == 32
        e = len
        e -= 1 while e > s && val.getbyte(e - 1) == 32
        sub = (s == 0 && e == len) ? val : val.byteslice(s, e - s)
        return sub unless sub.byteindex("  ")
        sub.gsub(/ {2,}/, " ")
      end

      def attr_decl_from_external?(qname, aname)
        int_dtd = @doc.internal_subset
        return false if int_dtd && int_dtd._has_attr_decl?(qname, aname)
        ext_dtd = @doc.external_subset
        ext_dtd ? ext_dtd._has_attr_decl?(qname, aname) : false
      end

      def lookup_dtd_attr_decls(qname)
        int_dtd = @doc.internal_subset
        ext_dtd = @doc.external_subset
        int_map = int_dtd ? int_dtd._attr_decls_for(qname) : nil
        ext_map = ext_dtd ? ext_dtd._attr_decls_for(qname) : nil
        return int_map unless ext_map
        return ext_map unless int_map
        ext_map.merge(int_map)
      end

      def push_xmlns_decl(attr_qname, val, new_depth)
        ns_prefix = attr_qname.bytesize == 5 ? nil : -attr_qname.byteslice(6, attr_qname.bytesize - 6)
        if ns_prefix
          if val.empty?
            record_error("xmlns:#{ns_prefix}: Empty XML namespace is not allowed", level: 2, domain: 3)
            return nil
          elsif ns_prefix == "xml"
            if val != XML_NS_URI
              record_error("xml namespace prefix mapped to wrong URI", level: 2, domain: 3)
            end
            return nil
          elsif ns_prefix == "xmlns"
            record_error("redefinition of the xmlns prefix is forbidden", level: 2, domain: 3)
            return nil
          elsif val == XML_NS_URI
            record_error("xml namespace URI mapped to wrong prefix", level: 2, domain: 3)
            return nil
          elsif val == XMLNS_NS_URI
            record_error("reuse of the xmlns namespace name is forbidden", level: 2, domain: 3)
            return nil
          end
        else
          if val == XML_NS_URI
            record_error("xml namespace URI cannot be the default namespace", level: 2, domain: 3)
            return nil
          elsif val == XMLNS_NS_URI
            record_error("reuse of the xmlns namespace name is forbidden", level: 2, domain: 3)
            return nil
          end
        end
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
          elsif (acolon = an.byteindex(":")) && valid_qname_split?(an, acolon)
            qslot = split_qname(an, acolon)
            aprefix = @qname_prefs[qslot]
            alocal  = @qname_locals[qslot]
            resolved = lookup_active_ns_cached(aprefix)
            if resolved
              attrs_arr[i]     = alocal
              attrs_arr[i + 2] = resolved
            else
              record_error("Namespace prefix #{aprefix} for #{alocal} on #{elem_local} is not defined", level: 2, domain: 3)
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
              if ns1.nil? && ns2.nil?
                record_error("Attribute #{n1} redefined", level: 3)
              elsif ns1 && ns2
                if ns1.prefix == ns2.prefix
                  record_error("Attribute #{n1} redefined", level: 3)
                elsif ns1.href == ns2.href
                  record_error("Namespaced Attribute #{n1} in '#{ns1.href}' redefined", level: 2, domain: 3)
                end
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
        need_enc = @is_ascii == 0 && !out.ascii_only?
        out.force_encoding(Encoding::ASCII_8BIT) if need_enc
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

        out.force_encoding(Encoding::UTF_8) if need_enc
        @next_amp = amp || (pos < qend ? @len : (@next_amp < qend ? (str.byteindex("&", qend) || @len) : @next_amp))
        out
      end

      def normalize_attr_value(val)
        vlen = val.bytesize
        return val if vlen == 0

        has_amp = false
        has_ws = false
        has_lt = false
        i = 0
        while i < vlen
          b = val.getbyte(i)
          if b == 38 # '&'
            has_amp = true
          elsif b == 60 # '<'
            has_lt = true
          elsif b == 10 || b == 13 || b == 9
            has_ws = true
          end
          i += 1
        end
        record_error("Unescaped '<' not allowed in attributes values") if has_lt
        return val if !has_amp && !has_ws

        if has_ws
          val.gsub!("\r\n", " ") if val.byteindex("\r\n")
          val.tr!("\r\n\t", "   ")
        end

        if has_amp
          if !@noent && (ents = @doc._entities) && _contains_custom_entity?(val, ents)
            @last_raw_attr_val = val
          end
          val = self.class._decode_entities_into(val, @doc, true, entity_error_callback, 0, active_entities_map, entity_stats_pair, @huge, @has_unloaded_ext_dtd, true)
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
          if semi && semi > amp + 1
            ref_start = amp + 1
            if val.getbyte(ref_start) != 35 # '#'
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
        depth = @depth

        if depth > min_depth
          expected = @qname_stack[depth]
          elen = expected.bytesize
          end_pos = pos + elen
          if end_pos < len && str.getbyte(end_pos) == 62 # '>'
            k = 0
            while k < elen
              return parse_end_tag_slow(parent, is_fragment) unless str.getbyte(pos + k) == expected.getbyte(k)
              k += 1
            end
            @pos = end_pos + 1
            pop_namespaces(depth) if @ns_top_depth == depth
            depth -= 1
            @depth = depth
            return @elem_stack[depth]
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
          if !@has_root && !is_fragment
            record_error("Start tag expected, '<' not found")
            @pos = len
          else
            record_error("Extra content at the end of the document")
          end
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

        pop_namespaces(@depth) if @ns_top_depth == @depth
        @depth -= 1
        @elem_stack[@depth]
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
        return if depths.empty? || !(depths[-1] == depth)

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
          @pos = @len
          return
        end
        content = str.byteslice(start, close - start)
        if content.byteindex("--") || content.end_with?("-")
          record_error("Double hyphen within comment")
        end
        @pos = close + 3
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
        len = @len
        pi_start = @pos - 2
        advance_line_to(pi_start) if @next_nl < pi_start
        start_line = @line
        target = scan_name
        unless target
          record_error("xmlParsePI : no target name")
          close = str.byteindex("?>", @pos)
          @pos = close ? close + 2 : len
          return
        end

        close = str.byteindex("?>", @pos)
        if !is_fragment && pi_start == 0 && @depth == 0 && (target.equal?("xml") || target == "xml")
          unless close
            record_error("parsing XML declaration: '?>' expected")
            gt = str.byteindex(">", @pos)
            @pos = gt ? gt + 1 : len
            return
          end
          parse_xml_decl(str, @pos, close)
          @pos = close + 2
          return
        end

        if target.casecmp?("xml")
          if pi_start == 0 && !is_fragment && @depth == 0
            record_error("Invalid PI name")
          else
            record_error("XML declaration allowed only at the start of the document")
          end
        end

        # After PI target, MUST be immediately '?>' or XML whitespace!
        if @pos < len
          nb = str.getbyte(@pos)
          unless (nb == 63 && @pos + 1 < len && str.getbyte(@pos + 1) == 62) || xml_ws_byte?(nb)
            record_error("ParsePI: PI #{target} space expected")
          end
        end

        unless close
          record_error("ParsePI: PI #{target} never end ...")
          @pos = len
          return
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

        if data && data.byteindex("\r")
          data = data.gsub("\r\n", "\n")
          data.tr!("\r", "\n")
        end
        if target.byteindex(":")
          record_error("colons are forbidden from PI names '#{target}'", level: 2, domain: 3)
        end
        parent._append_child_fast(XML::ProcessingInstruction._fast_new(@doc, target, data, start_line))
      end

      def parse_xml_decl(str, dstart, close)
        p = dstart
        # Must have whitespace after 'xml'
        ws_start = p
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        if p == ws_start
          record_error("Blank needed here")
          return
        end

        # Must have 'version' (zero-alloc byte check!)
        unless p + 7 <= close &&
               str.getbyte(p) == 118 && str.getbyte(p + 1) == 101 && str.getbyte(p + 2) == 114 &&
               str.getbyte(p + 3) == 115 && str.getbyte(p + 4) == 105 && str.getbyte(p + 5) == 111 &&
               str.getbyte(p + 6) == 110
          record_error("Malformed declaration expecting version")
          return
        end
        p += 7
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        unless p < close && str.getbyte(p) == 61 # '='
          record_error("Malformed declaration expecting version")
          return
        end
        p += 1
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        unless p < close && ((q = str.getbyte(p)) == 34 || q == 39)
          record_error("String not started expecting ' or \"")
          return
        end
        p += 1
        vstart = p
        qend = str.byteindex(q == 34 ? '"' : "'", vstart)
        unless qend && qend < close
          record_error("String not closed expecting \" or '")
          return
        end
        vlen = qend - vstart
        unless vlen == 3 && str.getbyte(vstart) == 49 && str.getbyte(vstart + 1) == 46 && str.getbyte(vstart + 2) == 48 # "1.0"
          ver = str.byteslice(vstart, vlen)
          if ver.match?(/\A1\.[0-9]+\z/)
            record_error("Unsupported version '#{ver}'") if @old10 && ver != "1.0"
          else
            record_error("Invalid XML version '#{ver}'")
          end
          @doc._version = ver
        end
        p = qend + 1

        # Optional encoding and/or standalone
        ws_before = p
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        return if p >= close

        # Check 'encoding' (zero-alloc byte check!)
        if p + 8 <= close &&
           str.getbyte(p) == 101 && str.getbyte(p + 1) == 110 && str.getbyte(p + 2) == 99 &&
           str.getbyte(p + 3) == 111 && str.getbyte(p + 4) == 100 && str.getbyte(p + 5) == 105 &&
           str.getbyte(p + 6) == 110 && str.getbyte(p + 7) == 103
          record_error("Blank needed here") if p == ws_before
          p += 8
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && str.getbyte(p) == 61
            record_error("parsing XML declaration: '=' expected")
            return
          end
          p += 1
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && ((q = str.getbyte(p)) == 34 || q == 39)
            record_error("String not started expecting ' or \"")
            return
          end
          p += 1
          estart = p
          qend = str.byteindex(q == 34 ? '"' : "'", estart)
          unless qend && qend < close
            record_error("String not closed expecting \" or '")
            return
          end
          elen = qend - estart
          # Zero-alloc fast path for standard UTF-8 / utf-8 encoding name
          unless elen == 5 && str.getbyte(estart + 3) == 45 && str.getbyte(estart + 4) == 56 &&
                 ((str.getbyte(estart) == 85 && str.getbyte(estart + 1) == 84 && str.getbyte(estart + 2) == 70) ||
                  (str.getbyte(estart) == 117 && str.getbyte(estart + 1) == 116 && str.getbyte(estart + 2) == 102))
            enc = str.byteslice(estart, elen)
            unless RE_ENC_NAME.match?(enc)
              record_error("Invalid XML encoding name")
            else
              @doc._encoding = enc if @doc._encoding.nil?
            end
          else
            @doc._encoding = (str.getbyte(estart) == 85 ? "UTF-8" : "utf-8") if @doc._encoding.nil?
          end
          p = qend + 1

          ws_before = p
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          return if p >= close
        end

        # Check 'standalone' (zero-alloc byte check!)
        if p + 10 <= close &&
           str.getbyte(p) == 115 && str.getbyte(p + 1) == 116 && str.getbyte(p + 2) == 97 &&
           str.getbyte(p + 3) == 110 && str.getbyte(p + 4) == 100 && str.getbyte(p + 5) == 97 &&
           str.getbyte(p + 6) == 108 && str.getbyte(p + 7) == 111 && str.getbyte(p + 8) == 110 &&
           str.getbyte(p + 9) == 101
          record_error("Blank needed here") if p == ws_before
          p += 10
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && str.getbyte(p) == 61
            record_error("parsing XML declaration: '=' expected")
            return
          end
          p += 1
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && ((q = str.getbyte(p)) == 34 || q == 39)
            record_error("String not started expecting ' or \"")
            return
          end
          p += 1
          sstart = p
          qend = str.byteindex(q == 34 ? '"' : "'", sstart)
          unless qend && qend < close
            record_error("String not closed expecting \" or '")
            return
          end
          sval = str.byteslice(sstart, qend - sstart)
          if sval == "yes" || sval == "no"
            @doc._standalone = sval
          else
            record_error("standalone accepts only 'yes' or 'no'")
          end
          p = qend + 1

          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          return if p >= close
        end

        record_error("parsing XML declaration: '?>' expected")
      end

      def validate_text_decl(str, dstart, close)
        p = dstart
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        # Optional version="1.0"
        if p + 7 <= close && str.byteslice(p, 7) == "version"
          p += 7
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && str.getbyte(p) == 61
            record_error("Malformed declaration expecting version")
            return
          end
          p += 1
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          unless p < close && ((q = str.getbyte(p)) == 34 || q == 39)
            record_error("String not started expecting ' or \"")
            return
          end
          qend = str.byteindex(q == 34 ? '"' : "'", p + 1)
          unless qend && qend < close
            record_error("String not closed expecting \" or '")
            return
          end
          ver = str.byteslice(p + 1, qend - p - 1)
          if ver != "1.0"
            record_error("Version mismatch between document and entity")
          end
          p = qend + 1
          ws_before = p
          p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
          record_error("Blank needed here") if p == ws_before && p < close
        end

        # Encoding is REQUIRED in TextDecl
        unless p + 8 <= close && str.byteslice(p, 8) == "encoding"
          record_error("Malformed text declaration expecting encoding")
          return
        end
        p += 8
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        unless p < close && str.getbyte(p) == 61
          record_error("parsing XML declaration: '=' expected")
          return
        end
        p += 1
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        unless p < close && ((q = str.getbyte(p)) == 34 || q == 39)
          record_error("String not started expecting ' or \"")
          return
        end
        qend = str.byteindex(q == 34 ? '"' : "'", p + 1)
        unless qend && qend < close
          record_error("String not closed expecting \" or '")
          return
        end
        enc = str.byteslice(p + 1, qend - p - 1)
        record_error("Invalid XML encoding name") unless RE_ENC_NAME.match?(enc)
        p = qend + 1
        p += 1 while p < close && xml_ws_byte?(str.getbyte(p))
        record_error("parsing XML declaration: '?>' expected") if p < close
      end

      RE_PUBID_CHAR = /\A[ \r\nA-Za-z0-9\-'()+,.:\/=?;!*\#@$_%]*\z/.freeze

      def parse_doctype(parent)
        ws_start = @pos
        skip_ws
        if @pos == ws_start
          record_error("Space required after 'DOCTYPE'")
        end
        name = scan_name
        unless name
          record_error("xmlParseDocTypeDecl : no DOCTYPE name !")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        ws_after_name = @pos
        skip_ws
        had_ws = @pos > ws_after_name
        external_id = nil
        system_id = nil

        if @pos + 6 <= @len && @str.byteslice(@pos, 6) == "PUBLIC" &&
           (@pos + 6 >= @len || !name_char_byte?(@str.getbyte(@pos + 6)))
          record_error("Space required after the DOCTYPE name") unless had_ws
          @pos += 6
          ws_p = @pos
          skip_ws
          record_error("Space required after 'PUBLIC'") if @pos == ws_p
          external_id = scan_pubid_literal
          ws_s = @pos
          skip_ws
          record_error("Space required after the Public Identifier") if @pos == ws_s
          system_id = scan_system_literal
        elsif @pos + 6 <= @len && @str.byteslice(@pos, 6) == "SYSTEM" &&
              (@pos + 6 >= @len || !name_char_byte?(@str.getbyte(@pos + 6)))
          record_error("Space required after the DOCTYPE name") unless had_ws
          @pos += 6
          ws_s = @pos
          skip_ws
          record_error("Space required after 'SYSTEM'") if @pos == ws_s
          system_id = scan_system_literal
        end

        skip_ws

        dtd = XML::DTD._fast_new(@doc, name, external_id, system_id)
        @doc._internal_subset = dtd
        parent._append_child_fast(dtd)
        @has_ext_dtd_decl = true if system_id && !system_id.empty?

        if @pos < @len && @str.getbyte(@pos) == 91 # '[' internal subset
          @pos += 1
          parse_dtd_subset(dtd, is_external: false)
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

      def name_char_byte?(b)
        (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46 || b >= 128
      end

      def scan_pubid_literal
        val = scan_quoted_string_strict("Unfinished System or Public ID \" or ' expected")
        return nil unless val
        unless RE_PUBID_CHAR.match?(val)
          record_error("Invalid PubidChar in Public ID")
        end
        val
      end

      def scan_system_literal(forbid_fragment: true)
        val = scan_quoted_string_strict("SystemLiteral \" or ' expected")
        return nil unless val
        if forbid_fragment && val.byteindex("#")
          record_error("Fragment not allowed")
        end
        val
      end

      def scan_quoted_string_strict(missing_msg)
        dtd_pop_exhausted
        if @pos >= @len
          record_error(missing_msg)
          return nil
        end
        q = @str.getbyte(@pos)
        unless q == 34 || q == 39
          record_error(missing_msg)
          return nil
        end
        @pos += 1
        start = @pos
        qchar = q == 34 ? '"' : "'"
        qend = @str.byteindex(qchar, start)
        unless qend
          record_error("String not closed expecting \" or '")
          val = @str.byteslice(start, @len - start)
          @pos = @len
          return val
        end
        val = @str.byteslice(start, qend - start)
        @pos = qend + 1
        val
      end

      def _resolve_local_system_id(system_id, base_hint = nil, report_network: false)
        return nil if system_id.nil? || system_id.empty?
        if system_id.match?(/\A[a-zA-Z][a-zA-Z0-9+.-]*:\/\//) && !system_id.start_with?("file://")
          if report_network && (@options & OPT_NONET) != 0
            record_error("failed to load \"#{system_id}\": Attempt to load network entity", level: 2, code: 1543, domain: 8)
          end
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

      def expand_external_entity(parent, name, decl, line)
        active = active_entities_map
        if active[name]
          record_error("Detected an entity reference loop")
          return
        end

        base_hint = @ext_entity_bases ? @ext_entity_bases[decl.name] : nil
        ext_path = _resolve_local_system_id(decl.system_id, base_hint, report_network: true)
        return unless ext_path

        ext_raw = File.binread(ext_path)
        return if ext_raw.empty?
        return if check_entity_amplification!(ext_raw.bytesize)

        saved_doc_enc = @doc._encoding
        active[name] = true
        begin
          sub = self.class.new(@doc, ext_raw, ext_path, nil, @options)
          sub.parse_fragment_into(parent, parent, active_entities: active, entity_stats: entity_stats_pair, in_entity: true, strip_text_decl: true)
        ensure
          @doc._encoding = saved_doc_enc
          active.delete(name)
        end
      rescue XML::SyntaxError
        raise
      rescue StandardError
        nil
      end

      def load_external_dtd(name, external_id, system_id)
        path = _resolve_local_system_id(system_id, nil, report_network: true)
        return false unless path

        ext_dtd = XML::DTD._fast_new(@doc, name, external_id, system_id)
        @doc._external_subset = ext_dtd
        saved_str = @str
        saved_len = @len
        saved_pos = @pos
        saved_base = @dtd_base_dir
        saved_inputs = @dtd_inputs
        saved_ext = @dtd_is_external
        saved_in_pe = @dtd_in_pe
        begin
          dtd_text = read_xml_entity_file(path)
          return false unless dtd_text
          @str = dtd_text
          @len = dtd_text.bytesize
          @pos = 0
          @dtd_base_dir = File.dirname(path)
          @dtd_inputs = []
          @dtd_is_external = true
          @dtd_in_pe = false
          parse_dtd_subset(ext_dtd, is_external: true)
          true
        ensure
          @str = saved_str
          @len = saved_len
          @pos = saved_pos
          @dtd_base_dir = saved_base
          @dtd_inputs = saved_inputs
          @dtd_is_external = saved_ext
          @dtd_in_pe = saved_in_pe
        end
      rescue XML::SyntaxError
        raise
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

      # --- Strict XML 1.0 DTD Subset & PE Input Stack ---

      def dtd_pop_exhausted
        inputs = @dtd_inputs
        return unless inputs
        while @pos >= @len && !inputs.empty?
          prev = inputs.pop
          @str = prev[0]
          @len = prev[1]
          @pos = prev[2]
          @dtd_base_dir = prev[3]
          @active_entities&.delete(prev[4]) if prev[4]
          @dtd_in_pe = prev[5]
        end
      end

      def dtd_peek_byte
        dtd_pop_exhausted
        @pos < @len ? @str.getbyte(@pos) : -1
      end

      def dtd_pe_allowed_here?
        @dtd_is_external || @dtd_in_pe
      end

      def dtd_push_pe(dtd, wrap_spaces: true)
        @has_pe_ref = true
        # Current @pos is at '%'
        @pos += 1
        pe_name = scan_name
        unless pe_name
          record_error("PEReference: no name")
          return false
        end
        unless @pos < @len && @str.getbyte(@pos) == 59 # ';'
          record_error("PEReference: expecting ';'")
          return false
        end
        @pos += 1

        pe_decl = @doc.internal_subset&._param_entity(pe_name)
        pe_decl ||= dtd._param_entity(pe_name)
        pe_decl ||= @doc.external_subset&._param_entity(pe_name)
        unless pe_decl
          # Undeclared PE: FATAL if no external subset (or standalone="yes"), ERROR otherwise.
          lvl = (@doc._standalone == "yes" || !@has_ext_dtd_decl) ? 3 : 2
          record_error("Entity '#{pe_name}' not defined", level: lvl)
          return false
        end

        active_key = "%#{pe_name}"
        active = active_entities_map
        if active[active_key]
          record_error("Detected an entity reference loop")
          return false
        end

        pe_base = @dtd_base_dir
        pe_text = if pe_decl.content
          pe_decl.content
        elsif pe_decl.system_id && !pe_decl.system_id.empty?
          base_hint = @ext_entity_bases ? @ext_entity_bases[active_key] : @dtd_base_dir
          ext_path = _resolve_local_system_id(
            pe_decl.system_id,
            base_hint,
            report_network: (@options & (OPT_DTDLOAD | OPT_DTDVALID | OPT_NOENT)) != 0,
          )
          if ext_path
            pe_base = File.dirname(ext_path)
            read_xml_entity_file(ext_path)
          end
        end
        return false unless pe_text
        return false if check_entity_amplification!(pe_text.bytesize)

        (@dtd_inputs ||= []) << [@str, @len, @pos, @dtd_base_dir, active_key, @dtd_in_pe]
        active[active_key] = true
        @str = wrap_spaces ? " #{pe_text} " : pe_text
        @len = @str.bytesize
        @pos = 0
        @dtd_base_dir = pe_base
        @dtd_in_pe = true
        true
      end

      # Skip XML whitespace in DTD; expands inline %pe; when allowed (external subset / inside PE).
      # Returns true if at least one whitespace byte (or PE boundary) was consumed.
      def dtd_skip_ws(dtd, allow_pe: true)
        had_ws = false
        while true
          dtd_pop_exhausted
          break if @pos >= @len
          b = @str.getbyte(@pos)
          if b == 32 || b == 9 || b == 10 || b == 13
            @pos += 1
            had_ws = true
          elsif b == 37 && allow_pe # '%'
            if dtd_pe_allowed_here?
              break unless dtd_push_pe(dtd, wrap_spaces: true)
              had_ws = true
            else
              record_error("PEReferences forbidden in internal subset")
              break
            end
          else
            break
          end
        end
        had_ws
      end

      def dtd_scan_name(dtd, allow_pe: true)
        while true
          b = dtd_peek_byte
          return nil if b < 0
          if b == 37 && allow_pe
            if dtd_pe_allowed_here?
              return nil unless dtd_push_pe(dtd, wrap_spaces: true)
              dtd_skip_ws(dtd, allow_pe: true)
              next
            else
              record_error("PEReferences forbidden in internal subset")
              return nil
            end
          end
          break
        end
        scan_name
      end

      def dtd_scan_nmtoken(dtd)
        while true
          b = dtd_peek_byte
          return nil if b < 0
          if b == 37
            if dtd_pe_allowed_here?
              return nil unless dtd_push_pe(dtd, wrap_spaces: true)
              dtd_skip_ws(dtd, allow_pe: true)
              next
            else
              record_error("PEReferences forbidden in internal subset")
              return nil
            end
          end
          break
        end

        str = @str
        len = @len
        start = @pos
        pos = start
        while pos < len
          b = str.getbyte(pos)
          if b < 128
            unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46
              break
            end
            pos += 1
          else
            cp, clen = decode_utf8_cp(str, pos, len)
            break unless cp && valid_name_char_cp?(cp)
            pos += clen
          end
        end
        @pos = pos
        pos > start ? str.byteslice(start, pos - start) : nil
      end

      def dtd_match_keyword?(kw)
        dtd_pop_exhausted
        klen = kw.bytesize
        return false if @pos + klen > @len
        return false unless @str.byteslice(@pos, klen) == kw
        @pos + klen == @len || !name_char_byte?(@str.getbyte(@pos + klen))
      end

      def parse_dtd_subset(dtd, is_external:, stop_on_cdend: false)
        saved_ext = @dtd_is_external
        @dtd_is_external = is_external
        @dtd_inputs ||= []
        begin
          while true
            # Skip plain whitespace (at subset top-level, %pe; is handled explicitly below)
            while true
              dtd_pop_exhausted
              break if @pos >= @len
              b = @str.getbyte(@pos)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              @pos += 1
            end
            break if @pos >= @len

            b = @str.getbyte(@pos)
            if b == 93 # ']'
              if stop_on_cdend && @pos + 2 < @len && @str.getbyte(@pos + 1) == 93 && @str.getbyte(@pos + 2) == 62 # ']]>'
                @pos += 3
                return :cdend
              elsif !is_external && !@dtd_in_pe && !stop_on_cdend
                @pos += 1
                return :end
              else
                record_error(is_external ? "Content error in the external subset" : "Content error in the internal subset")
                @pos += 1
              end
            elsif b == 60 # '<'
              if @pos + 3 < @len && @str.byteslice(@pos, 4) == "<!--"
                @pos += 4
                cstart = @pos
                close = @str.byteindex("-->", @pos)
                if close
                  ccontent = @str.byteslice(cstart, close - cstart)
                  if ccontent.byteindex("--") || ccontent.end_with?("-")
                    record_error("Double hyphen within comment")
                  end
                  if ccontent.byteindex("\r")
                    ccontent = ccontent.gsub("\r\n", "\n")
                    ccontent.tr!("\r", "\n")
                  end
                  dtd._append_child_fast(XML::Comment._fast_new(@doc, ccontent, @line))
                  @pos = close + 3
                else
                  record_error("Comment not terminated")
                  @pos = @len
                end
              elsif @pos + 1 < @len && @str.getbyte(@pos + 1) == 63 # '<?'
                @pos += 2
                pi_target = scan_name
                unless pi_target
                  record_error("xmlParsePI : no target name")
                  close = @str.byteindex("?>", @pos)
                  @pos = close ? close + 2 : @len
                  next
                end
                if pi_target.casecmp?("xml")
                  record_error("XML declaration allowed only at the start of the document")
                  close = @str.byteindex("?>", @pos)
                  @pos = close ? close + 2 : @len
                  next
                end
                if @pos < @len
                  nb = @str.getbyte(@pos)
                  unless (nb == 63 && @pos + 1 < @len && @str.getbyte(@pos + 1) == 62) || xml_ws_byte?(nb)
                    record_error("ParsePI: PI #{pi_target} space expected")
                  end
                end
                if pi_target.byteindex(":")
                  record_error("colons are forbidden from PI names '#{pi_target}'", level: 2, domain: 3)
                end
                close = @str.byteindex("?>", @pos)
                if close
                  dstart = @pos
                  while dstart < close
                    wb = @str.getbyte(dstart)
                    break unless wb == 32 || wb == 9 || wb == 10 || wb == 13
                    dstart += 1
                  end
                  pi_data = (@pos == close) ? nil : (dstart < close ? @str.byteslice(dstart, close - dstart) : "")
                  if pi_data && pi_data.byteindex("\r")
                    pi_data = pi_data.gsub("\r\n", "\n")
                    pi_data.tr!("\r", "\n")
                  end
                  dtd._append_child_fast(XML::ProcessingInstruction._fast_new(@doc, pi_target, pi_data, @line))
                  @pos = close + 2
                else
                  record_error("ParsePI: PI #{pi_target} never end ...")
                  @pos = @len
                end
              elsif @pos + 2 < @len && @str.getbyte(@pos + 1) == 33 && @str.getbyte(@pos + 2) == 91 # '<!['
                if is_external || @dtd_in_pe
                  parse_conditional_section(dtd)
                else
                  record_error("Content error in the internal subset")
                  @pos += 3
                end
              elsif @pos + 8 <= @len && @str.byteslice(@pos, 8) == "<!ENTITY"
                parse_entity_decl(dtd)
              elsif @pos + 9 <= @len && @str.byteslice(@pos, 9) == "<!ELEMENT"
                parse_element_decl(dtd)
              elsif @pos + 9 <= @len && @str.byteslice(@pos, 9) == "<!ATTLIST"
                parse_attlist_decl(dtd)
              elsif @pos + 10 <= @len && @str.byteslice(@pos, 10) == "<!NOTATION"
                parse_notation_decl(dtd)
              else
                record_error(is_external ? "Content error in the external subset" : "Content error in the internal subset")
                gt = @str.byteindex(">", @pos)
                @pos = gt ? gt + 1 : @len
              end
            elsif b == 37 # '%' top-level PEReference
              dtd_push_pe(dtd, wrap_spaces: false)
            else
              record_error(is_external ? "Content error in the external subset" : "Content error in the internal subset")
              @pos += 1
            end
          end

          if stop_on_cdend
            record_error("XML conditional section not closed")
          elsif !is_external && !@dtd_in_pe
            record_error("DOCTYPE improperly terminated")
          end
          :eof
        ensure
          # Clean up any leftover PE frames if exiting early
          @dtd_is_external = saved_ext
        end
      end

      def parse_conditional_section(dtd)
        start_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 3 # skip "<!["
        dtd_skip_ws(dtd, allow_pe: true)
        kw = dtd_scan_name(dtd, allow_pe: true)
        unless kw == "INCLUDE" || kw == "IGNORE"
          record_error("conditional section INCLUDE or IGNORE keyword expected")
          return
        end
        dtd_skip_ws(dtd, allow_pe: true)
        unless dtd_peek_byte == 91 # '['
          record_error("XML conditional section '[' expected")
          return
        end
        @pos += 1

        if kw == "INCLUDE"
          parse_dtd_subset(dtd, is_external: true, stop_on_cdend: true)
        else
          # IGNORE section: track nested '<![ ... ]]>' depth without interpreting markup
          depth = 1
          while depth > 0
            dtd_pop_exhausted
            if @pos >= @len
              record_error("XML conditional section not closed")
              return
            end
            next_open = @str.byteindex("<![", @pos)
            next_close = @str.byteindex("]]>", @pos)
            if next_close.nil?
              record_error("XML conditional section not closed")
              @pos = @len
              return
            elsif next_open && next_open < next_close
              depth += 1
              @pos = next_open + 3
            else
              depth -= 1
              @pos = next_close + 3
            end
          end
        end
        end_depth = @dtd_inputs ? @dtd_inputs.length : 0
        if @dtdvalid && end_depth != start_depth
          record_error("All markup of the conditional section is not in the same entity", level: 2, code: 531, domain: 23)
        end
      end

      def xml_ws_byte?(b)
        b == 32 || b == 9 || b == 10 || b == 13
      end

      def read_xml_entity_file(path)
        raw = File.binread(path)
        return "" if raw.empty?

        saved_doc_enc = @doc._encoding
        sub = self.class.new(@doc, raw, path, nil, @options)
        sub.send(:prepare_input, raw, nil)
        @doc._encoding = saved_doc_enc
        s = sub.instance_variable_get(:@str)
        if s && s.bytesize >= 6 && s.getbyte(0) == 60 && s.getbyte(1) == 63 &&
           s.getbyte(2) == 120 && s.getbyte(3) == 109 && s.getbyte(4) == 108 &&
           xml_ws_byte?(s.getbyte(5))
          close = s.byteindex("?>", 6)
          if close
            validate_text_decl(s, 6, close) unless @recover
            s = s.byteslice(close + 2, s.bytesize - close - 2)
          else
            record_error("parsing XML declaration: '?>' expected")
          end
        end
        if s && !@recover
          if (m = s.match(/[\x00-\x08\x0B\x0C\x0E-\x1F]/))
            record_error("PCDATA invalid Char value #{m[0].getbyte(0)}")
          end
          unless s.ascii_only?
            if s.byteindex("\uFFFE")
              record_error("PCDATA invalid Char value 65534")
            elsif s.byteindex("\uFFFF")
              record_error("PCDATA invalid Char value 65535")
            end
          end
        end
        s || ""
      rescue XML::SyntaxError
        @doc._encoding = saved_doc_enc if defined?(saved_doc_enc)
        raise
      rescue StandardError
        @doc._encoding = saved_doc_enc if defined?(saved_doc_enc)
        nil
      end

      def parse_entity_decl(dtd)
        decl_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 8 # skip "<!ENTITY"
        had_ws = dtd_skip_ws(dtd, allow_pe: false)
        unless had_ws
          record_error("Space required after 'ENTITY'")
        end

        is_param = false
        if dtd_peek_byte == 37 # '%'
          # Distinguish '<!ENTITY % name ...>' (PEDecl: '%' followed by XML whitespace)
          # from '<!ENTITY %pe; ...>' (PEReference inside external DTD markup decl).
          nb = (@pos + 1 < @len) ? @str.getbyte(@pos + 1) : -1
          if xml_ws_byte?(nb)
            is_param = true
            @pos += 1
            dtd_skip_ws(dtd, allow_pe: true)
          elsif dtd_pe_allowed_here?
            dtd_push_pe(dtd, wrap_spaces: true)
            dtd_skip_ws(dtd, allow_pe: false)
            if dtd_peek_byte == 37
              nb2 = (@pos + 1 < @len) ? @str.getbyte(@pos + 1) : -1
              if xml_ws_byte?(nb2)
                is_param = true
                @pos += 1
                dtd_skip_ws(dtd, allow_pe: true)
              end
            end
          else
            # e.g. '<!ENTITY %foo "bar">' missing space after '%' in internal subset!
            is_param = true
            @pos += 1
            record_error("Space required after '%'")
          end
        end

        name = dtd_scan_name(dtd, allow_pe: true)
        unless name
          record_error("xmlParseEntityDecl: no name")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end
        if name.byteindex(":")
          record_error("colons are forbidden from entities names '#{name}'", level: 2, domain: 3)
        end

        had_ws_name = dtd_skip_ws(dtd, allow_pe: true)
        unless had_ws_name
          record_error("Space required after the entity name")
        end

        ext_id = nil
        sys_id = nil
        raw_content = nil
        content = nil
        etype = if is_param
          XML::EntityDecl::INTERNAL_PARAMETER
        else
          XML::EntityDecl::INTERNAL_GENERAL
        end

        b = dtd_peek_byte
        if b == 34 || b == 39 # '"' or "'"
          raw_content = scan_quoted_string_strict("Entity value required")
          content = parse_entity_value(raw_content, dtd)
        elsif dtd_match_keyword?("SYSTEM")
          @pos += 6
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after 'SYSTEM'")
          end
          sys_id = scan_system_literal
          etype = is_param ? XML::EntityDecl::EXTERNAL_PARAMETER : XML::EntityDecl::EXTERNAL_GENERAL_PARSED
        elsif dtd_match_keyword?("PUBLIC")
          @pos += 6
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after 'PUBLIC'")
          end
          ext_id = scan_pubid_literal
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after the Public Identifier")
          end
          sys_id = scan_system_literal
          etype = is_param ? XML::EntityDecl::EXTERNAL_PARAMETER : XML::EntityDecl::EXTERNAL_GENERAL_PARSED
        else
          record_error("Entity value required")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        had_ws_after_val = dtd_skip_ws(dtd, allow_pe: true)
        if !is_param && (etype == XML::EntityDecl::EXTERNAL_GENERAL_PARSED) && dtd_match_keyword?("NDATA")
          record_error("Space required before 'NDATA'") unless had_ws_after_val
          @pos += 5
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after 'NDATA'")
          end
          ndata_name = dtd_scan_name(dtd, allow_pe: true)
          unless ndata_name
            record_error("Name expected in NDATA")
          end
          content = ndata_name
          raw_content = nil
          etype = XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
          dtd_skip_ws(dtd, allow_pe: true)
        end

        if dtd_peek_byte == 62 # '>'
          @pos += 1
          end_depth = @dtd_inputs ? @dtd_inputs.length : 0
          if end_depth < decl_depth
            record_error("Entity declaration doesn't start and stop in the same entity", level: 3)
          elsif @dtdvalid && end_depth != decl_depth
            record_error("Entity declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
          end
        else
          record_error("xmlParseEntityDecl: entity #{name} not terminated")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
        end

        # XML 1.0 §4.2 / libxml2: predefined entities & duplicate declarations are ignored (first wins).
        if is_param
          return if dtd._has_param_entity?(name)
          decl = XML::EntityDecl._fast_new(@doc, name, etype, ext_id, sys_id, content, raw_content)
          dtd._register_param_entity(decl)
          if sys_id && @dtd_base_dir
            (@ext_entity_bases ||= {})["%#{name}"] ||= @dtd_base_dir
          end
          dtd._append_child_fast(decl)
          return
        end

        if PREDEFINED_ENTITIES.key?(name)
          pre_val = PREDEFINED_ENTITIES[name]
          if content && !((name == "lt" && content == "<") || (name == "amp" && content == "&"))
            decoded_pre = self.class._decode_entities_into(content, @doc, false, nil)
            if decoded_pre == pre_val && !dtd._has_entity?(name)
              decl = XML::EntityDecl._fast_new(@doc, name, etype, ext_id, sys_id, content, raw_content)
              dtd._register_entity(decl)
              dtd._append_child_fast(decl)
            end
          end
          return
        end
        return if dtd._has_entity?(name)

        decl = XML::EntityDecl._fast_new(@doc, name, etype, ext_id, sys_id, content, raw_content)
        @doc._set_entity(name, decl) unless @doc._entities && @doc._entities.key?(name)
        if sys_id && @dtd_base_dir
          (@ext_entity_bases ||= {})[name] ||= @dtd_base_dir
        end
        dtd._register_entity(decl)
        dtd._append_child_fast(decl)
      end

      def parse_entity_value(raw, dtd)
        return "" if raw.nil? || raw.empty?

        len = raw.bytesize
        out = String.new(capacity: len, encoding: Encoding::UTF_8)
        pos = 0
        while pos < len
          b = raw.getbyte(pos)
          if b == 38 # '&'
            if pos + 1 < len && raw.getbyte(pos + 1) == 35 # '&#'
              semi = raw.byteindex(";", pos + 2)
              if semi
                cp = self.class._parse_char_ref(raw, pos + 2, semi)
                if cp && self.class._valid_xml_char?(cp)
                  out << cp
                  pos = semi + 1
                  next
                else
                  if pos + 2 < len && raw.getbyte(pos + 2) == 120
                    record_error("CharRef: invalid hexadecimal value")
                  else
                    record_error("CharRef: invalid decimal value")
                  end
                  pos = semi + 1
                  next
                end
              else
                record_error("CharRef: invalid decimal value")
                out << "&"
                pos += 1
                next
              end
            else
              # General EntityRef syntax validation inside EntityValue (bypassed, NOT expanded!)
              nstart = pos + 1
              nend = scan_name_end_in(raw, nstart, len)
              if nend == nstart
                record_error("xmlParseStringEntityRef: no name")
                out << "&"
                pos += 1
              elsif nend >= len || raw.getbyte(nend) != 59 # ';'
                record_error("EntityRef: expecting ';'")
                out << raw.byteslice(pos, nend - pos)
                pos = nend
              else
                out << raw.byteslice(pos, nend - pos + 1)
                pos = nend + 1
              end
            end
          elsif b == 37 # '%'
            nstart = pos + 1
            nend = scan_name_end_in(raw, nstart, len)
            if !dtd_pe_allowed_here?
              if nend > nstart && nend < len && raw.getbyte(nend) == 59
                record_error("PEReferences forbidden in internal subset")
              else
                record_error("EntityValue: '%' forbidden except for entities references")
              end
              out << "%"
              pos += 1
            elsif nend == nstart
              record_error("xmlParseStringPEReference: no name")
              out << "%"
              pos += 1
            elsif nend >= len || raw.getbyte(nend) != 59
              record_error("EntityValue: '%' forbidden except for entities references")
              out << raw.byteslice(pos, nend - pos)
              pos = nend
            else
              pe_name = raw.byteslice(nstart, nend - nstart)
              pe_decl = @doc.internal_subset&._param_entity(pe_name) || dtd._param_entity(pe_name) || @doc.external_subset&._param_entity(pe_name)
              if pe_decl
                active_key = "%#{pe_name}"
                active = active_entities_map
                if active[active_key]
                  record_error("Detected an entity reference loop")
                else
                  pe_val = if pe_decl.content
                    pe_decl.content
                  elsif pe_decl.system_id && !pe_decl.system_id.empty?
                    base_hint = @ext_entity_bases ? @ext_entity_bases[active_key] : @dtd_base_dir
                    ext_path = _resolve_local_system_id(pe_decl.system_id, base_hint)
                    ext_path ? read_xml_entity_file(ext_path) : nil
                  end
                  if pe_val && !check_entity_amplification!(pe_val.bytesize)
                    active[active_key] = true
                    begin
                      out << parse_entity_value(pe_val, dtd)
                    ensure
                      active.delete(active_key)
                    end
                  end
                end
              else
                lvl = (@doc._standalone == "yes" || !@has_ext_dtd_decl) ? 3 : 2
                record_error("Entity '#{pe_name}' not defined", level: lvl)
              end
              pos = nend + 1
            end
          else
            # Fast copy up to next '&' or '%'
            na = raw.byteindex("&", pos) || len
            np = raw.byteindex("%", pos) || len
            nxt = na < np ? na : np
            out << raw.byteslice(pos, nxt - pos)
            pos = nxt
          end
        end
        out
      end

      def scan_name_end_in(str, start, len)
        return start if start >= len
        b0 = str.getbyte(start)
        if b0 < 128
          return start unless (b0 >= 97 && b0 <= 122) || (b0 >= 65 && b0 <= 90) || b0 == 95 || b0 == 58
          pos = start + 1
        else
          cp, clen = decode_utf8_cp(str, start, len)
          return start unless cp && valid_name_start_cp?(cp)
          pos = start + clen
        end
        while pos < len
          b = str.getbyte(pos)
          if b < 128
            break unless (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 58 || b == 45 || b == 95 || b == 46
            pos += 1
          else
            cp, clen = decode_utf8_cp(str, pos, len)
            break unless cp && valid_name_char_cp?(cp)
            pos += clen
          end
        end
        pos
      end

      def parse_element_decl(dtd)
        decl_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 9 # skip "<!ELEMENT"
        unless dtd_skip_ws(dtd, allow_pe: true)
          record_error("Space required after 'ELEMENT'")
        end
        name = dtd_scan_name(dtd, allow_pe: true)
        unless name
          record_error("xmlParseElementDecl: no name for Element")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end
        unless dtd_skip_ws(dtd, allow_pe: true)
          record_error("Space required after the element name")
        end

        etype = nil
        content_model = nil

        if dtd_match_keyword?("EMPTY")
          @pos += 5
          etype = XML::ElementDecl::EMPTY
        elsif dtd_match_keyword?("ANY")
          @pos += 3
          etype = XML::ElementDecl::ANY
        elsif dtd_peek_byte == 40 # '('
          etype, content_model = parse_element_content_decl(dtd)
        else
          record_error("xmlParseElementDecl: 'EMPTY', 'ANY' or '(' expected")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        dtd_skip_ws(dtd, allow_pe: true)
        if dtd_peek_byte == 62 # '>'
          @pos += 1
          end_depth = @dtd_inputs ? @dtd_inputs.length : 0
          if end_depth < decl_depth
            record_error("Element declaration doesn't start and stop in the same entity", level: 3)
          elsif @dtdvalid && end_depth != decl_depth
            record_error("Element declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
          end
        else
          record_error("expected '>'")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
        end

        if dtd._has_element?(name)
          dtd._record_dup_element(name)
          return
        end

        prefix = nil
        local = name
        if (ci = name.index(":"))
          prefix = name[0, ci]
          local = name[(ci + 1)..]
        end

        decl = XML::ElementDecl._fast_new(@doc, local, etype, content_model, prefix, nil)
        dtd._register_element(decl)
        dtd._append_child_fast(decl)
      end

      def parse_element_content_decl(dtd)
        grp_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 1 # skip '('
        dtd_skip_ws(dtd, allow_pe: true)

        # Check for Mixed content: '(' S? '#PCDATA' ...
        if dtd_peek_byte == 35 # '#'
          if @pos + 7 <= @len && @str.byteslice(@pos, 7) == "#PCDATA" &&
             (@pos + 7 >= @len || !name_char_byte?(@str.getbyte(@pos + 7)))
            @pos += 7
            cm = parse_mixed_content_decl(dtd, grp_depth)
            return [XML::ElementDecl::MIXED, cm]
          else
            record_error("ContentDecl : Name or '(' expected")
            return [XML::ElementDecl::ELEMENT, nil]
          end
        end

        cm = parse_children_group_body(dtd, grp_depth)
        [XML::ElementDecl::ELEMENT, cm]
      end

      def parse_mixed_content_decl(dtd, grp_depth = 0)
        dtd_skip_ws(dtd, allow_pe: true)
        b = dtd_peek_byte
        if b == 41 # ')'
          @pos += 1
          end_depth = @dtd_inputs ? @dtd_inputs.length : 0
          if @dtdvalid && end_depth != grp_depth
            record_error("Element content declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
          end
          # '(#PCDATA)' or '(#PCDATA)*' are valid; '(#PCDATA)?' and '(#PCDATA)+' are NOT!
          nb = dtd_peek_byte
          if nb == 42 # '*'
            @pos += 1
            return XML::ElementContent.new(@doc, type: XML::ElementContent::PCDATA, occur: XML::ElementContent::MULT)
          elsif nb == 63 || nb == 43 # '?' or '+'
            record_error("MixedContentDecl : '|' or ')*' expected")
            @pos += 1
          end
          return XML::ElementContent.new(@doc, type: XML::ElementContent::PCDATA, occur: XML::ElementContent::ONCE)
        end

        items = [XML::ElementContent.new(@doc, type: XML::ElementContent::PCDATA, occur: XML::ElementContent::ONCE)]
        while true
          b = dtd_peek_byte
          if b == 124 # '|'
            @pos += 1
            dtd_skip_ws(dtd, allow_pe: true)
            nm = dtd_scan_name(dtd, allow_pe: true)
            unless nm
              record_error("xmlParseElementMixedContentDecl : Name expected")
              break
            end
            pref = nil
            loc = nm
            if (ci = nm.index(":"))
              pref = nm[0, ci]
              loc = nm[(ci + 1)..]
            end
            items << XML::ElementContent.new(@doc, type: XML::ElementContent::ELEMENT, occur: XML::ElementContent::ONCE, name: loc, prefix: pref)
            dtd_skip_ws(dtd, allow_pe: true)
          elsif b == 41 # ')'
            @pos += 1
            end_depth = @dtd_inputs ? @dtd_inputs.length : 0
            if @dtdvalid && end_depth != grp_depth
              record_error("Element content declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
            end
            if dtd_peek_byte == 42 # '*' REQUIRED when names are listed in Mixed!
              @pos += 1
            else
              record_error("MixedContentDecl : '|' or ')*' expected")
            end
            break
          else
            record_error("MixedContentDecl : '|' or ')*' expected")
            break
          end
        end

        # Build right-associative OR tree with occur: MULT on root
        tree = items[-1]
        i = items.length - 2
        while i >= 0
          occ = (i == 0) ? XML::ElementContent::MULT : XML::ElementContent::ONCE
          tree = XML::ElementContent.new(@doc, type: XML::ElementContent::OR, occur: occ, c1: items[i], c2: tree)
          i -= 1
        end
        tree
      end

      def parse_children_group_body(dtd, grp_depth = 0)
        items = []
        sep = nil

        while true
          dtd_skip_ws(dtd, allow_pe: true)
          b = dtd_peek_byte
          if b == 40 # '(' nested group
            sub_depth = @dtd_inputs ? @dtd_inputs.length : 0
            @pos += 1
            item = parse_children_group_body(dtd, sub_depth)
            items << item if item
          else
            nm = dtd_scan_name(dtd, allow_pe: true)
            unless nm
              record_error("ContentDecl : Name or '(' expected")
              break
            end
            occ = parse_dtd_occur
            pref = nil
            loc = nm
            if (ci = nm.index(":"))
              pref = nm[0, ci]
              loc = nm[(ci + 1)..]
            end
            items << XML::ElementContent.new(@doc, type: XML::ElementContent::ELEMENT, occur: occ, name: loc, prefix: pref)
          end

          dtd_skip_ws(dtd, allow_pe: true)
          b = dtd_peek_byte
          if b == 44 || b == 124 # ',' or '|'
            if sep.nil?
              sep = b
            elsif sep != b
              record_error("ContentDecl : ',' '|' or ')' expected")
              break
            end
            @pos += 1
          elsif b == 41 # ')'
            @pos += 1
            end_depth = @dtd_inputs ? @dtd_inputs.length : 0
            if @dtdvalid && end_depth != grp_depth
              record_error("Element content declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
            end
            break
          else
            record_error(items.length == 1 ? "xmlParseElementChildrenContentDecl : ')' expected" : "ContentDecl : ',' '|' or ')' expected")
            break
          end
        end

        occur = parse_dtd_occur
        return nil if items.empty?

        if items.length == 1
          node = items[0]
          if occur != XML::ElementContent::ONCE
            if node.occur == XML::ElementContent::ONCE
              node = XML::ElementContent.new(@doc, type: node.type, occur: occur, name: node.name, prefix: node.prefix, c1: node.c1, c2: node.c2)
            else
              # Preserve both inner and outer occurrence (e.g. (a+)? or (a+)*)
              combined = if occur == XML::ElementContent::MULT || node.occur == XML::ElementContent::MULT
                XML::ElementContent::MULT
              elsif (occur == XML::ElementContent::OPT && node.occur == XML::ElementContent::PLUS) ||
                    (occur == XML::ElementContent::PLUS && node.occur == XML::ElementContent::OPT)
                XML::ElementContent::MULT
              else
                occur
              end
              node = XML::ElementContent.new(@doc, type: node.type, occur: combined, name: node.name, prefix: node.prefix, c1: node.c1, c2: node.c2)
            end
          end
          return node
        end

        type = (sep == 124) ? XML::ElementContent::OR : XML::ElementContent::SEQ
        tree = items[-1]
        i = items.length - 2
        while i >= 0
          node_occur = (i == 0) ? occur : XML::ElementContent::ONCE
          tree = XML::ElementContent.new(@doc, type: type, occur: node_occur, c1: items[i], c2: tree)
          i -= 1
        end
        tree
      end

      def parse_dtd_occur
        b = dtd_peek_byte
        if b == 63 # '?'
          @pos += 1
          XML::ElementContent::OPT
        elsif b == 42 # '*'
          @pos += 1
          XML::ElementContent::MULT
        elsif b == 43 # '+'
          @pos += 1
          XML::ElementContent::PLUS
        else
          XML::ElementContent::ONCE
        end
      end

      def parse_attlist_decl(dtd)
        decl_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 9 # skip "<!ATTLIST"
        unless dtd_skip_ws(dtd, allow_pe: true)
          record_error("Space required after 'ATTLIST'")
        end
        elem_name = dtd_scan_name(dtd, allow_pe: true)
        unless elem_name
          record_error("ATTLIST: no name for Element")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        while true
          had_ws = dtd_skip_ws(dtd, allow_pe: true)
          b = dtd_peek_byte
          if b == 62 # '>'
            @pos += 1
            end_depth = @dtd_inputs ? @dtd_inputs.length : 0
            if end_depth < decl_depth
              record_error("Attribute list declaration doesn't start and stop in the same entity", level: 3)
            elsif @dtdvalid && end_depth != decl_depth
              record_error("Attribute list declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
            end
            break
          elsif b < 0
            record_error("expected '>'")
            break
          end

          unless had_ws
            record_error("Space required after the attribute default value")
          end

          aname = dtd_scan_name(dtd, allow_pe: true)
          unless aname
            record_error("ATTLIST: no name for Attribute")
            gt = @str.byteindex(">", @pos)
            @pos = gt ? gt + 1 : @len
            break
          end

          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after the attribute name")
          end

          # Attribute Type
          enum = []
          atype = nil
          tb = dtd_peek_byte
          if tb == 40 # '(' Enumeration
            @pos += 1
            atype = XML::AttributeDecl::ENUMERATION
            dtd_skip_ws(dtd, allow_pe: true)
            tok = dtd_scan_nmtoken(dtd)
            unless tok
              record_error("NmToken expected in ATTLIST enumeration")
              gt = @str.byteindex(">", @pos)
              @pos = gt ? gt + 1 : @len
              break
            end
            enum << tok
            while true
              dtd_skip_ws(dtd, allow_pe: true)
              eb = dtd_peek_byte
              if eb == 124 # '|'
                @pos += 1
                dtd_skip_ws(dtd, allow_pe: true)
                tok = dtd_scan_nmtoken(dtd)
                unless tok
                  record_error("NmToken expected in ATTLIST enumeration")
                  break
                end
                enum << tok
              elsif eb == 41 # ')'
                @pos += 1
                break
              else
                record_error("')' required to finish ATTLIST enumeration")
                break
              end
            end
          else
            tname = dtd_scan_name(dtd, allow_pe: true)
            if tname == "NOTATION"
              atype = XML::AttributeDecl::NOTATION
              unless dtd_skip_ws(dtd, allow_pe: true)
                record_error("Space required after 'NOTATION'")
              end
              unless dtd_peek_byte == 40 # '('
                record_error("'(' required to start ATTLIST enumeration")
                gt = @str.byteindex(">", @pos)
                @pos = gt ? gt + 1 : @len
                break
              end
              @pos += 1
              dtd_skip_ws(dtd, allow_pe: true)
              ntok = dtd_scan_name(dtd, allow_pe: true)
              unless ntok
                record_error("NOTATION: Name expected here")
                gt = @str.byteindex(">", @pos)
                @pos = gt ? gt + 1 : @len
                break
              end
              enum << ntok
              while true
                dtd_skip_ws(dtd, allow_pe: true)
                eb = dtd_peek_byte
                if eb == 124 # '|'
                  @pos += 1
                  dtd_skip_ws(dtd, allow_pe: true)
                  ntok = dtd_scan_name(dtd, allow_pe: true)
                  unless ntok
                    record_error("NOTATION: Name expected here")
                    break
                  end
                  enum << ntok
                elsif eb == 41 # ')'
                  @pos += 1
                  break
                else
                  record_error("')' required to finish ATTLIST enumeration")
                  break
                end
              end
            elsif tname && XML::AttributeDecl::TYPE_MAP.key?(tname)
              atype = XML::AttributeDecl::TYPE_MAP[tname]
            else
              record_error("'(' required to start ATTLIST enumeration")
              gt = @str.byteindex(">", @pos)
              @pos = gt ? gt + 1 : @len
              break
            end
          end

          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after the attribute type")
          end

          # DefaultDecl
          default_val = nil
          default_decl_type = :none
          db = dtd_peek_byte
          if db == 35 # '#'
            @pos += 1
            kw = dtd_scan_name(dtd, allow_pe: false)
            if kw == "REQUIRED"
              default_decl_type = :required
            elsif kw == "IMPLIED"
              default_decl_type = :implied
            elsif kw == "FIXED"
              default_decl_type = :fixed
              unless dtd_skip_ws(dtd, allow_pe: true)
                record_error("Space required after '#FIXED'")
              end
              raw_def = scan_quoted_string_strict("AttValue: \" or ' expected")
              default_val = normalize_dtd_attr_default(raw_def, atype) if raw_def
            else
              record_error("AttValue: \" or ' expected")
              gt = @str.byteindex(">", @pos)
              @pos = gt ? gt + 1 : @len
              break
            end
          elsif db == 34 || db == 39 # '"' or "'"
            default_decl_type = :default
            raw_def = scan_quoted_string_strict("AttValue: \" or ' expected")
            default_val = normalize_dtd_attr_default(raw_def, atype) if raw_def
          else
            record_error("AttValue: \" or ' expected")
            gt = @str.byteindex(">", @pos)
            @pos = gt ? gt + 1 : @len
            break
          end

          # XML 1.0 §3.3 / libxml2: first declaration for an attribute of a given element wins.
          next if dtd._has_attr_decl?(elem_name, aname)

          decl = XML::AttributeDecl._fast_new(@doc, aname, atype, default_val, enum, elem_name, nil, default_decl_type)
          dtd._register_attribute(decl)
          @has_dtd_attrs = true
          dtd._append_child_fast(decl)
          if (ed = dtd._element_decl(elem_name))
            ed._add_attr_decl(decl)
          end
        end
      end

      def normalize_dtd_attr_default(val, atype)
        if val.byteindex("<")
          record_error("Unescaped '<' not allowed in attributes values")
        end
        if val.byteindex("\r") || val.byteindex("\n") || val.byteindex("\t")
          val = val.gsub("\r\n", " ")
          val.tr!("\r\n\t", "   ")
        end
        if val.byteindex("&")
          val = self.class._decode_entities_into(val, @doc, true, entity_error_callback, 0, active_entities_map, entity_stats_pair, @huge, @has_unloaded_ext_dtd, true)
        end
        if atype != XML::AttributeDecl::CDATA
          val = collapse_xml_spaces(val)
        end
        val
      end

      def parse_notation_decl(dtd)
        decl_depth = @dtd_inputs ? @dtd_inputs.length : 0
        @pos += 10 # skip "<!NOTATION"
        unless dtd_skip_ws(dtd, allow_pe: true)
          record_error("Space required after 'NOTATION'")
        end
        name = dtd_scan_name(dtd, allow_pe: true)
        unless name
          record_error("Name expected in NOTATION declaration")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end
        if name.byteindex(":")
          record_error("colons are forbidden from notation names '#{name}'", level: 2, domain: 3)
        end
        unless dtd_skip_ws(dtd, allow_pe: true)
          record_error("Space required after '#{name}'")
        end

        pub_id = nil
        sys_id = nil
        if dtd_match_keyword?("PUBLIC")
          @pos += 6
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after 'PUBLIC'")
          end
          pub_id = scan_pubid_literal
          had_ws_pub = dtd_skip_ws(dtd, allow_pe: true)
          nb = dtd_peek_byte
          if nb == 34 || nb == 39 # optional SystemLiteral in NOTATION PUBLIC
            record_error("Space required after the Public Identifier") unless had_ws_pub
            sys_id = scan_system_literal(forbid_fragment: false)
          end
        elsif dtd_match_keyword?("SYSTEM")
          @pos += 6
          unless dtd_skip_ws(dtd, allow_pe: true)
            record_error("Space required after 'SYSTEM'")
          end
          sys_id = scan_system_literal(forbid_fragment: false)
        else
          record_error("SAX.xmlSAX2NotationDecl(#{name}) externalID or PublicID missing")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
          return
        end

        dtd_skip_ws(dtd, allow_pe: true)
        if dtd_peek_byte == 62 # '>'
          @pos += 1
          end_depth = @dtd_inputs ? @dtd_inputs.length : 0
          if end_depth < decl_depth
            record_error("Notation declaration doesn't start and stop in the same entity", level: 3)
          elsif @dtdvalid && end_depth != decl_depth
            record_error("Notation declaration doesn't start and stop in the same entity", level: 2, code: 531, domain: 23)
          end
        else
          record_error("'>' required to close NOTATION declaration")
          gt = @str.byteindex(">", @pos)
          @pos = gt ? gt + 1 : @len
        end
        dtd._register_notation(XML::Notation.new(name, pub_id, sys_id))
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
        raise err if level >= 3 && !@recover
      end
    end
  end
end
