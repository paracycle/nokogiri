# frozen_string_literal: true

require_relative "html5/entities"

module Nokogiri
  module Pure
    # ZJIT-optimized pure-Ruby HTML4 parser (libxml2-compatible).
    #
    # Mechanical sympathy design:
    # - Direct byte scanning with guarded `getbyte`, SIMD `byteindex`, 2-arg `byteslice`
    # - 256-entry frozen Fixnum character-class and ASCII-lowercase lookup tables
    # - Lossless Fixnum-packed lowercased tag & attribute interning (0 String allocs for common tags/attrs)
    # - Integer tag IDs + frozen Fixnum bitmask table for O(1) void/raw-text/head/auto-close checks
    # - Zero Regexp in hot loops, zero namespace stack overhead (HTML4 ignores XML namespaces)
    # - Direct flat attribute array construction without intermediate scratch copying
    class Html4Parser
      # Character class bitmasks for 256-entry lookup table
      MASK_WS            = 1  # \t \n \f \r ' '
      MASK_TAG_START     = 2  # A-Z a-z
      MASK_TAG_CHAR      = 4  # Any byte except WS, '/', '>' (libxml2 htmlParseHTMLName)
      MASK_ATTR_STOP     = 8  # WS, '=', '>', '/'
      MASK_UNQUOTED_STOP = 16 # WS, '>'

      CHAR_CLASS = begin
        tbl = Array.new(256, 0)
        # libxml2 2.15 htmlParseHTMLName(ctxt, 0): stops only at WS (\t \n \f \r ' '), '/', '>'
        (0..255).each { |b| tbl[b] |= MASK_TAG_CHAR }
        tbl[9]  = MASK_WS | MASK_ATTR_STOP | MASK_UNQUOTED_STOP # \t
        tbl[10] = MASK_WS | MASK_ATTR_STOP | MASK_UNQUOTED_STOP # \n
        tbl[12] = MASK_WS | MASK_ATTR_STOP | MASK_UNQUOTED_STOP # \f
        tbl[13] = MASK_WS | MASK_ATTR_STOP | MASK_UNQUOTED_STOP # \r
        tbl[32] = MASK_WS | MASK_ATTR_STOP | MASK_UNQUOTED_STOP # ' '

        (65..90).each  { |b| tbl[b] |= MASK_TAG_START } # A-Z
        (97..122).each { |b| tbl[b] |= MASK_TAG_START } # a-z

        tbl[47] = MASK_ATTR_STOP # / (also clears MASK_TAG_CHAR)
        tbl[61] |= MASK_ATTR_STOP # =
        tbl[62] = MASK_ATTR_STOP | MASK_UNQUOTED_STOP # > (also clears MASK_TAG_CHAR)
        tbl.freeze
      end

      LOWER_BYTE = Array.new(256) { |i| (i >= 65 && i <= 90) ? i + 32 : i }.freeze

      # 256-entry table for single-pass text special-byte scan (\n, &)
      TEXT_SPECIAL_BYTE = begin
        tbl = Array.new(256, false)
        tbl[10] = true # \n
        tbl[38] = true # &
        tbl.freeze
      end

      # 256-entry table for single-pass attribute value scan (\n, &)
      ATTR_SPECIAL_BYTE = begin
        tbl = Array.new(256, false)
        tbl[10] = true # \n
        tbl[38] = true # &
        tbl.freeze
      end

      # Frozen pre-interned indentation strings ("\n" + spaces, "\r\n" + spaces, "\n\t"...)
      INDENT_STRINGS      = Array.new(17) { |n| -("\n" + " " * n) }.freeze
      CRLF_INDENT_STRINGS = Array.new(17) { |n| -("\r\n" + " " * n) }.freeze
      TAB_INDENT_STRINGS  = Array.new(9)  { |n| -("\n" + "\t" * n) }.freeze

      # Standard HTML 4.0 Transitional default DOCTYPE (matches libxml2 htmlNewDoc)
      DEFAULT_DTD_EXTERNAL_ID = "-//W3C//DTD HTML 4.0 Transitional//EN"
      DEFAULT_DTD_SYSTEM_ID   = "http://www.w3.org/TR/REC-html40/loose.dtd"

      # Tag IDs (small Fixnums for O(1) array-indexed dispatch)
      TAG_UNKNOWN    = 0
      TAG_HTML       = 1
      TAG_HEAD       = 2
      TAG_BODY       = 3
      TAG_FRAMESET   = 4
      TAG_NOFRAMES   = 5
      TAG_P          = 6
      TAG_LI         = 7
      TAG_DT         = 8
      TAG_DD         = 9
      TAG_OPTION     = 10
      TAG_OPTGROUP   = 11
      TAG_SELECT     = 12
      TAG_TABLE      = 13
      TAG_THEAD      = 14
      TAG_TBODY      = 15
      TAG_TFOOT      = 16
      TAG_TR         = 17
      TAG_TD         = 18
      TAG_TH         = 19
      TAG_COLGROUP   = 20
      TAG_CAPTION    = 21
      TAG_A          = 22
      TAG_FORM       = 23
      TAG_H1         = 24
      TAG_H2         = 25
      TAG_H3         = 26
      TAG_H4         = 27
      TAG_H5         = 28
      TAG_H6         = 29
      TAG_UL         = 30
      TAG_OL         = 31
      TAG_DL         = 32
      TAG_DIR        = 33
      TAG_MENU       = 34
      TAG_TITLE      = 35
      TAG_META       = 36
      TAG_LINK       = 37
      TAG_BASE       = 38
      TAG_ISINDEX    = 39
      TAG_STYLE      = 40
      TAG_SCRIPT     = 41
      TAG_BR         = 42
      TAG_HR         = 43
      TAG_IMG        = 44
      TAG_INPUT      = 45
      TAG_AREA       = 46
      TAG_BASEFONT   = 47
      TAG_COL        = 48
      TAG_FRAME      = 49
      TAG_PARAM      = 50
      TAG_EMBED      = 51
      TAG_SOURCE     = 52
      TAG_TRACK      = 53
      TAG_WBR        = 54
      TAG_TEXTAREA   = 55
      TAG_XMP        = 56
      TAG_IFRAME     = 57
      TAG_NOEMBED    = 58
      TAG_PLAINTEXT  = 59
      TAG_DIV        = 60
      TAG_PRE        = 61
      TAG_BLOCKQUOTE = 62
      TAG_ADDRESS    = 63
      TAG_CENTER     = 64
      TAG_FIELDSET   = 65
      TAG_NOSCRIPT   = 66
      TAG_LISTING    = 67
      TAG_ARTICLE    = 68
      TAG_ASIDE      = 69
      TAG_FOOTER     = 70
      TAG_HEADER     = 71
      TAG_HGROUP     = 72
      TAG_MAIN       = 73
      TAG_NAV        = 74
      TAG_SECTION    = 75
      TAG_SPAN       = 76
      TAG_B          = 77
      TAG_I          = 78
      TAG_EM         = 79
      TAG_STRONG     = 80
      TAG_SMALL      = 81
      TAG_CODE       = 82
      TAG_ABBR       = 83
      TAG_LABEL      = 84
      TAG_BUTTON     = 85
      TAG_FONT       = 86
      TAG_U          = 87
      TAG_S          = 88
      TAG_SUB        = 89
      TAG_SUP        = 90
      TAG_TT         = 91
      TAG_BIG        = 92
      TAG_CITE       = 93
      TAG_Q          = 94
      TAG_OBJECT     = 95
      TAG_MAP        = 96
      TAG_INS        = 97
      TAG_DEL        = 98
      TAG_LEGEND     = 99
      TAG_BDO        = 100
      TAG_DFN        = 101
      TAG_KBD        = 102
      TAG_SAMP       = 103
      TAG_VAR        = 104
      TAG_ACRONYM    = 105
      TAG_APPLET     = 106
      TAG_STRIKE     = 107
      TAG_COUNT      = 108

      # Bitmasks in TAG_FLAGS[tag_id]
      FLAG_VOID              = 1   # Empty/void element (no end tag, never pushed on stack)
      FLAG_RAW_TEXT          = 2   # Raw text (script, style, xmp, plaintext, noembed) - no tags, no entities
      FLAG_RCDATA            = 4   # RCDATA (title, textarea) - no tags, decode entities
      FLAG_HEAD_ELEM         = 8   # Allowed inside <head> (title, meta, link, base, isindex, style, script)
      FLAG_CLOSES_P          = 16  # Block element that auto-closes an open <p>
      FLAG_AUTOCLOSE_SPECIAL = 32  # Has non-trivial auto-close or structural rules when opened
      FLAG_OPEN_CLOSABLE     = 64  # Can be auto-closed when sitting on top of the element stack
      FLAG_BLOCK_BOUNDARY    = 128 # Stops upward <p> search when auto-closing <p>

      TAG_NAME_TO_ID = {
        "html" => TAG_HTML, "head" => TAG_HEAD, "body" => TAG_BODY,
        "frameset" => TAG_FRAMESET, "noframes" => TAG_NOFRAMES,
        "p" => TAG_P, "li" => TAG_LI, "dt" => TAG_DT, "dd" => TAG_DD,
        "option" => TAG_OPTION, "optgroup" => TAG_OPTGROUP, "select" => TAG_SELECT,
        "table" => TAG_TABLE, "thead" => TAG_THEAD, "tbody" => TAG_TBODY,
        "tfoot" => TAG_TFOOT, "tr" => TAG_TR, "td" => TAG_TD, "th" => TAG_TH,
        "colgroup" => TAG_COLGROUP, "caption" => TAG_CAPTION,
        "a" => TAG_A, "form" => TAG_FORM,
        "h1" => TAG_H1, "h2" => TAG_H2, "h3" => TAG_H3,
        "h4" => TAG_H4, "h5" => TAG_H5, "h6" => TAG_H6,
        "ul" => TAG_UL, "ol" => TAG_OL, "dl" => TAG_DL, "dir" => TAG_DIR, "menu" => TAG_MENU,
        "title" => TAG_TITLE, "meta" => TAG_META, "link" => TAG_LINK,
        "base" => TAG_BASE, "isindex" => TAG_ISINDEX, "style" => TAG_STYLE, "script" => TAG_SCRIPT,
        "br" => TAG_BR, "hr" => TAG_HR, "img" => TAG_IMG, "input" => TAG_INPUT,
        "area" => TAG_AREA, "basefont" => TAG_BASEFONT, "col" => TAG_COL,
        "frame" => TAG_FRAME, "param" => TAG_PARAM, "embed" => TAG_EMBED,
        "source" => TAG_SOURCE, "track" => TAG_TRACK, "wbr" => TAG_WBR,
        "textarea" => TAG_TEXTAREA, "xmp" => TAG_XMP, "iframe" => TAG_IFRAME,
        "noembed" => TAG_NOEMBED, "plaintext" => TAG_PLAINTEXT,
        "div" => TAG_DIV, "pre" => TAG_PRE, "blockquote" => TAG_BLOCKQUOTE,
        "address" => TAG_ADDRESS, "center" => TAG_CENTER, "fieldset" => TAG_FIELDSET,
        "noscript" => TAG_NOSCRIPT, "listing" => TAG_LISTING,
        "article" => TAG_ARTICLE, "aside" => TAG_ASIDE, "footer" => TAG_FOOTER,
        "header" => TAG_HEADER, "hgroup" => TAG_HGROUP, "main" => TAG_MAIN,
        "nav" => TAG_NAV, "section" => TAG_SECTION,
        "span" => TAG_SPAN, "b" => TAG_B, "i" => TAG_I, "em" => TAG_EM,
        "strong" => TAG_STRONG, "small" => TAG_SMALL, "code" => TAG_CODE,
        "abbr" => TAG_ABBR, "label" => TAG_LABEL, "button" => TAG_BUTTON,
        "font" => TAG_FONT, "u" => TAG_U, "s" => TAG_S, "sub" => TAG_SUB,
        "sup" => TAG_SUP, "tt" => TAG_TT, "big" => TAG_BIG, "cite" => TAG_CITE,
        "q" => TAG_Q, "object" => TAG_OBJECT, "map" => TAG_MAP, "ins" => TAG_INS,
        "del" => TAG_DEL, "legend" => TAG_LEGEND, "bdo" => TAG_BDO, "dfn" => TAG_DFN,
        "kbd" => TAG_KBD, "samp" => TAG_SAMP, "var" => TAG_VAR, "acronym" => TAG_ACRONYM,
        "applet" => TAG_APPLET, "strike" => TAG_STRIKE,
      }.freeze

      TAG_FLAGS = begin
        f = Array.new(TAG_COUNT, 0)

        # Void elements
        [TAG_AREA, TAG_BASE, TAG_BASEFONT, TAG_BR, TAG_COL, TAG_FRAME, TAG_HR,
         TAG_IMG, TAG_INPUT, TAG_ISINDEX, TAG_LINK, TAG_META, TAG_PARAM,
         TAG_EMBED, TAG_SOURCE, TAG_TRACK, TAG_WBR].each { |id| f[id] |= FLAG_VOID }

        # Raw text elements (libxml2 DATA_RAWTEXT / DATA_SCRIPT)
        [TAG_SCRIPT, TAG_STYLE, TAG_XMP, TAG_NOEMBED, TAG_NOFRAMES, TAG_IFRAME, TAG_PLAINTEXT].each do |id|
          f[id] |= FLAG_RAW_TEXT
        end

        # RCDATA elements
        [TAG_TITLE, TAG_TEXTAREA].each { |id| f[id] |= FLAG_RCDATA }

        # Head elements
        [TAG_TITLE, TAG_META, TAG_LINK, TAG_BASE, TAG_ISINDEX, TAG_STYLE, TAG_SCRIPT].each { |id| f[id] |= FLAG_HEAD_ELEM }

        # Elements that auto-close <p> (matches libxml2 HTMLparser.c htmlStartClose)
        [TAG_P, TAG_DIV, TAG_PRE, TAG_BLOCKQUOTE, TAG_ADDRESS, TAG_CENTER, TAG_FIELDSET,
         TAG_NOSCRIPT, TAG_LISTING, TAG_TABLE, TAG_FORM, TAG_H1, TAG_H2, TAG_H3,
         TAG_H4, TAG_H5, TAG_H6, TAG_UL, TAG_OL, TAG_DL, TAG_DT, TAG_DD, TAG_DIR, TAG_MENU,
         TAG_LI, TAG_CAPTION, TAG_COL, TAG_COLGROUP, TAG_TBODY, TAG_TD, TAG_TFOOT, TAG_TH, TAG_TR,
         TAG_BODY, TAG_FRAMESET, TAG_HEAD, TAG_TITLE,
         TAG_HR, TAG_ISINDEX, TAG_NOFRAMES, TAG_XMP,
         TAG_ARTICLE, TAG_ASIDE, TAG_FOOTER, TAG_HEADER, TAG_HGROUP,
         TAG_MAIN, TAG_NAV, TAG_SECTION].each { |id| f[id] |= FLAG_CLOSES_P }

        # Special auto-close / structural tags when opened
        [TAG_HTML, TAG_HEAD, TAG_BODY, TAG_FRAMESET,
         TAG_LI, TAG_DT, TAG_DD, TAG_OPTION, TAG_OPTGROUP,
         TAG_THEAD, TAG_TBODY, TAG_TFOOT, TAG_TR, TAG_TD, TAG_TH,
         TAG_COLGROUP, TAG_CAPTION, TAG_A].each { |id| f[id] |= FLAG_AUTOCLOSE_SPECIAL }

        # Tags that can be auto-closed when sitting on top of the stack
        [TAG_HEAD, TAG_P, TAG_LI, TAG_DT, TAG_DD, TAG_OPTION, TAG_OPTGROUP,
         TAG_THEAD, TAG_TBODY, TAG_TFOOT, TAG_TR, TAG_TD, TAG_TH,
         TAG_COLGROUP, TAG_CAPTION, TAG_A].each { |id| f[id] |= FLAG_OPEN_CLOSABLE }

        # Block boundaries that stop upward search for <p>
        [TAG_HTML, TAG_BODY, TAG_DIV, TAG_TABLE, TAG_THEAD, TAG_TBODY, TAG_TFOOT,
         TAG_TR, TAG_TD, TAG_TH, TAG_LI, TAG_DT, TAG_DD, TAG_UL, TAG_OL, TAG_DL,
         TAG_BLOCKQUOTE, TAG_FORM, TAG_FIELDSET, TAG_ADDRESS, TAG_CENTER,
         TAG_OBJECT, TAG_BUTTON, TAG_CAPTION, TAG_IFRAME, TAG_NOFRAMES,
         TAG_NOSCRIPT, TAG_APPLET, TAG_ARTICLE, TAG_ASIDE, TAG_FOOTER,
         TAG_HEADER, TAG_MAIN, TAG_NAV, TAG_SECTION].each { |id| f[id] |= FLAG_BLOCK_BOUNDARY }

        f.freeze
      end

      # Pre-packed Fixnum lookup tables for standard HTML4 tag names (<= 7 bytes and 8..14 bytes)
      PACKED_TAG_NAME  = {}
      PACKED_TAG_ID    = {}
      PACKED_TAG_ENTRY = {} # Single-lookup [frozen_name, tag_id, flags] tuple!
      PACKED_TAG_NAME2 = {}
      PACKED_TAG_ID2   = {}
      PACKED_TAG_ENTRY2 = {}

      def self._pack_key(name)
        k = 1
        i = 0
        len = name.bytesize
        while i < len
          k = (k << 8) | name.getbyte(i)
          i += 1
        end
        k
      end

      TAG_NAME_TO_ID.each do |name, id|
        frozen_name = -name
        flags = TAG_FLAGS[id]
        entry = [frozen_name, id, flags].freeze
        nlen = name.bytesize
        if nlen <= 7
          k1 = _pack_key(name)
          PACKED_TAG_NAME[k1]  = frozen_name
          PACKED_TAG_ID[k1]    = id
          PACKED_TAG_ENTRY[k1] = entry
        else
          k1 = _pack_key(name.byteslice(0, 7))
          k2 = _pack_key(name.byteslice(7, nlen - 7))
          (PACKED_TAG_NAME2[k1]  ||= {})[k2] = frozen_name
          (PACKED_TAG_ID2[k1]    ||= {})[k2] = id
          (PACKED_TAG_ENTRY2[k1] ||= {})[k2] = entry
        end
      end
      PACKED_TAG_NAME.freeze
      PACKED_TAG_ID.freeze
      PACKED_TAG_ENTRY.freeze
      PACKED_TAG_NAME2.each_value(&:freeze)
      PACKED_TAG_NAME2.freeze
      PACKED_TAG_ID2.each_value(&:freeze)
      PACKED_TAG_ID2.freeze
      PACKED_TAG_ENTRY2.each_value(&:freeze)
      PACKED_TAG_ENTRY2.freeze

      # Inline Fixnum constants for the hottest HTML tags (0 Hash lookups!)
      KEY_SPAN = _pack_key("span")
      KEY_BR   = _pack_key("br")
      KEY_A    = _pack_key("a")
      KEY_P    = _pack_key("p")
      KEY_LI   = _pack_key("li")
      KEY_DIV  = _pack_key("div")
      KEY_TD   = _pack_key("td")
      KEY_TR   = _pack_key("tr")
      KEY_LINK = _pack_key("link")
      KEY_H2   = _pack_key("h2")
      KEY_IMG  = _pack_key("img")

      # Inline Fixnum constants for the hottest HTML attributes (0 Hash lookups!)
      KEY_CLASS = _pack_key("class")
      KEY_HREF  = _pack_key("href")
      KEY_STYLE = _pack_key("style")
      KEY_TITLE = _pack_key("title")
      KEY_ID    = _pack_key("id")
      KEY_SRC   = _pack_key("src")
      KEY_REL   = _pack_key("rel")
      KEY_TYPE  = _pack_key("type")

      # Frozen ASCII single-character strings for zero-alloc numeric entity decoding (e.g. &#40; -> "(")
      ASCII_CHARS = Array.new(128) { |i| -i.chr(Encoding::UTF_8) }.freeze

      # Windows-1252 C1 replacement table (0x80..0x9F) per WHATWG / libxml2 >= 2.14
      WIN1252_C1 = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
      ].freeze

      REPLACEMENT_CHAR = -"\uFFFD"

      # Pre-packed Fixnum lookup table for common HTML attribute names (<= 7 bytes)
      COMMON_ATTRS = %w[
        id class href src alt title style rel type name value target action method
        width height border align valign colspan rowspan size max min for lang dir
        charset content media role scope rows cols tabindex disabled checked
        selected readonly multiple noshade nowrap compact ismap nohref noresize
        defer declare onclick onload onunload onsubmit onfocus onblur onchange
        xmlns summary profile cite frame rules abbr axis headers span label
        enctype accept start prompt clear color face shape coords usemap
        cellpadding cellspacing http-equiv accesskey maxlength frameborder
        scrolling marginwidth marginheight longdesc codebase archive classid
        standby valuetype codetype language event datetime
      ].freeze

      PACKED_ATTR_NAME  = {}
      PACKED_ATTR_NAME2 = {}
      COMMON_ATTRS.each do |name|
        frozen_name = -name
        nlen = name.bytesize
        if nlen <= 7
          k1 = 1
          i = 0
          while i < nlen
            k1 = (k1 << 8) | name.getbyte(i)
            i += 1
          end
          PACKED_ATTR_NAME[k1] = frozen_name
        elsif nlen <= 14
          k1 = 1
          k2 = 1
          i = 0
          while i < nlen
            if i < 7
              k1 = (k1 << 8) | name.getbyte(i)
            else
              k2 = (k2 << 8) | name.getbyte(i)
            end
            i += 1
          end
          (PACKED_ATTR_NAME2[k1] ||= {})[k2] = frozen_name
        end
      end
      PACKED_ATTR_NAME.freeze
      PACKED_ATTR_NAME2.each_value(&:freeze)
      PACKED_ATTR_NAME2.freeze

      # Standard HTML4 boolean attributes (valueless attr gets value == attr_name in DOM)
      BOOLEAN_ATTRS = {
        "checked" => "checked",
        "compact" => "compact",
        "declare" => "declare",
        "defer" => "defer",
        "disabled" => "disabled",
        "ismap" => "ismap",
        "multiple" => "multiple",
        "nohref" => "nohref",
        "noresize" => "noresize",
        "noshade" => "noshade",
        "nowrap" => "nowrap",
        "readonly" => "readonly",
        "selected" => "selected",
      }.freeze

      # ParseOptions bitmasks
      OPT_RECOVER   = XML::ParseOptions::RECOVER
      OPT_NOERROR   = XML::ParseOptions::NOERROR
      OPT_NOWARNING = XML::ParseOptions::NOWARNING
      OPT_NOBLANKS  = XML::ParseOptions::NOBLANKS
      OPT_NOCDATA   = XML::ParseOptions::NOCDATA
      OPT_HUGE      = XML::ParseOptions::HUGE
      OPT_NOIMPLIED = 1 << 13 # libxml2 HTML_PARSE_NOIMPLIED

      MAX_DEPTH      = 256
      MAX_DEPTH_HUGE = 2048

      ENTITY_CHARS = HTML4::EntityLookup::ENTITY_CHARS
      ENTITY_CHARS_PACKED = begin
        tbl = {}
        Html5::Entities::SEMI_ENTITIES.each do |name, value|
          nlen = name.bytesize
          next if nlen > 7

          key = 1
          i = 0
          while i < nlen
            key = (key << 8) | name.getbyte(i)
            i += 1
          end
          tbl[key] = value
        end
        tbl.freeze
      end

      class << self
        def parse(input, url, encoding, options_int, doc_class = HTML4::Document)
          doc = doc_class.allocate
          doc._init_document("1.0", XML::Node::HTML_DOCUMENT_NODE)
          doc._url = url if url
          doc.send(:initialize)

          parser = new(doc, input, url, encoding, options_int, false)
          parser.parse_document
          doc._decorate_children if doc._has_decorators?
          doc
        end

        def parse_in_context(context_node, contents, options_int)
          doc = context_node.document
          wrapper = XML::Element._fast_new(doc, "__context__", 0)

          parser = new(doc, contents, doc.url, doc.encoding, options_int, true)
          parser.parse_fragment_into(wrapper)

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

        # Fast HTML4 entity decoder over a slice [start_pos, end_pos) of `str` (0 throwaway byteslice!)
        # Single-entity spans like "&#40;" or "&nbsp;" return a frozen String with 0 allocations!
        def decode_html_entities(str, in_attr = false)
          amp = str.byteindex("&")
          return str unless amp

          decode_html_entities_slice(str, 0, str.bytesize, amp, in_attr)
        end

        def decode_html_entities_slice(str, start_pos, end_pos, first_amp = nil, in_attr = false)
          amp = first_amp || str.byteindex("&", start_pos)
          if amp.nil? || amp >= end_pos
            return (start_pos == 0 && end_pos == str.bytesize) ? str : str.byteslice(start_pos, end_pos - start_pos)
          end

          packed_tbl  = ENTITY_CHARS_PACKED
          ascii_chars = ASCII_CHARS

          # Ultra-fast 0-alloc path for single-entity spans (e.g. "&#40;", "&#41;", "&nbsp;", "&quot;")
          if amp == start_pos
            ref_start = start_pos + 1
            if ref_start < end_pos
              b0 = str.getbyte(ref_start)
              if b0 == 35 # '#'
                i = ref_start + 1
                if i < end_pos
                  hb = str.getbyte(i)
                  val = 0
                  digits = 0
                  if hb == 120 || hb == 88
                    i += 1
                    while i < end_pos
                      cb = str.getbyte(i)
                      if cb >= 48 && cb <= 57
                        val = (val << 4) | (cb - 48)
                        digits += 1
                      elsif cb >= 65 && cb <= 70
                        val = (val << 4) | (cb - 55)
                        digits += 1
                      elsif cb >= 97 && cb <= 102
                        val = (val << 4) | (cb - 87)
                        digits += 1
                      elsif cb == 59
                        i += 1
                        break
                      else
                        break
                      end
                      val = 0x110000 if val > 0x10FFFF
                      i += 1
                    end
                  else
                    while i < end_pos
                      cb = str.getbyte(i)
                      if cb >= 48 && cb <= 57
                        val = val * 10 + (cb - 48)
                        digits += 1
                      elsif cb == 59
                        i += 1
                        break
                      else
                        break
                      end
                      val = 0x110000 if val > 0x10FFFF
                      i += 1
                    end
                  end
                  if i == end_pos && digits > 0
                    if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF)
                      return REPLACEMENT_CHAR
                    end
                    return ascii_chars[val] if val < 128
                    val = WIN1252_C1[val - 0x80] if val <= 0x9F
                    out_single = +""
                    out_single << val
                    return out_single
                  end
                end
              elsif str.getbyte(end_pos - 1) == 59 && (end_pos - ref_start) <= 10 # ';'
                j = ref_start
                semi_pos = end_pos - 1
                key = 1
                all_alnum = true
                while j < semi_pos
                  cb = str.getbyte(j)
                  if (cb >= 65 && cb <= 90) || (cb >= 97 && cb <= 122) || (cb >= 48 && cb <= 57)
                    key = (key << 8) | cb if (j - ref_start) < 7
                    j += 1
                  else
                    all_alnum = false
                    break
                  end
                end
                if all_alnum
                  nlen = semi_pos - ref_start
                  ch = if nlen <= 7
                    packed_tbl[key]
                  else
                    Html5::Entities::SEMI_ENTITIES[str.byteslice(ref_start, nlen)]
                  end
                  return ch if ch
                end
              end
            end
          end

          out = "".dup
          pos = start_pos

          while amp && amp < end_pos
            out << str.byteslice(pos, amp - pos) if amp > pos
            ref_start = amp + 1
            if ref_start < end_pos
              b0 = str.getbyte(ref_start)
              if b0 == 35 # '#' numeric char ref
                i = ref_start + 1
                if i < end_pos
                  hb = str.getbyte(i)
                  val = 0
                  digits = 0
                  if hb == 120 || hb == 88 # 'x' or 'X'
                    i += 1
                    while i < end_pos
                      cb = str.getbyte(i)
                      if cb >= 48 && cb <= 57
                        val = (val << 4) | (cb - 48)
                        digits += 1
                      elsif cb >= 65 && cb <= 70
                        val = (val << 4) | (cb - 55)
                        digits += 1
                      elsif cb >= 97 && cb <= 102
                        val = (val << 4) | (cb - 87)
                        digits += 1
                      elsif cb == 59 # ';'
                        i += 1
                        break
                      else
                        break
                      end
                      val = 0x110000 if val > 0x10FFFF
                      i += 1
                    end
                  else
                    while i < end_pos
                      cb = str.getbyte(i)
                      if cb >= 48 && cb <= 57
                        val = val * 10 + (cb - 48)
                        digits += 1
                      elsif cb == 59 # ';'
                        i += 1
                        break
                      else
                        break
                      end
                      val = 0x110000 if val > 0x10FFFF
                      i += 1
                    end
                  end
                  if digits > 0
                    if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF)
                      val = 0xFFFD
                    elsif val >= 0x80 && val <= 0x9F
                      val = WIN1252_C1[val - 0x80]
                    end
                    out << val
                    pos = i
                    amp = str.byteindex("&", pos)
                    next
                  end
                end
              elsif (b0 >= 65 && b0 <= 90) || (b0 >= 97 && b0 <= 122) # A-Z / a-z
                j = ref_start
                limit = ref_start + 32 # longest HTML5 named reference plus its semicolon
                limit = end_pos if limit > end_pos
                key = 1
                found_semi = false
                while j < limit
                  cb = str.getbyte(j)
                  if cb == 59 # ';'
                    found_semi = true
                    break
                  elsif (cb >= 65 && cb <= 90) || (cb >= 97 && cb <= 122) || (cb >= 48 && cb <= 57)
                    key = (key << 8) | cb if (j - ref_start) < 7
                    j += 1
                  else
                    break
                  end
                end
                if found_semi
                  nlen = j - ref_start
                  ch = if nlen <= 7
                    packed_tbl[key]
                  else
                    Html5::Entities::SEMI_ENTITIES[str.byteslice(ref_start, nlen)]
                  end
                  if ch
                    out << ch
                    pos = j + 1
                    amp = str.byteindex("&", pos)
                    next
                  end
                elsif j > ref_start
                  # Semicolon-less legacy HTML entity (libxml2 HTMLparser.c rules):
                  # - In attribute values: decode only if NOT followed by [A-Za-z0-9=]
                  # - In text: longest prefix match in the legacy entity table
                  if in_attr
                    next_b = j < end_pos ? str.getbyte(j) : -1
                    unless next_b == 61 || (next_b >= 48 && next_b <= 57) ||
                        (next_b >= 65 && next_b <= 90) || (next_b >= 97 && next_b <= 122)
                      nlen = j - ref_start
                      ch = Html5::Entities::LEGACY_ENTITIES[str.byteslice(ref_start, nlen)]
                      if ch
                        out << ch
                        pos = j
                        amp = str.byteindex("&", pos)
                        next
                      end
                    end
                  else
                    k = j
                    matched_ch = nil
                    while k >= ref_start + 2
                      nlen = k - ref_start
                      ch = Html5::Entities::LEGACY_ENTITIES[str.byteslice(ref_start, nlen)]
                      if ch
                        matched_ch = ch
                        break
                      end
                      k -= 1
                    end
                    if matched_ch
                      out << matched_ch
                      pos = k
                      amp = str.byteindex("&", pos)
                      next
                    end
                  end
                end
              end
            end

            out << "&"
            pos = amp + 1
            amp = str.byteindex("&", pos)
          end

          out << str.byteslice(pos, end_pos - pos) if pos < end_pos
          out
        end
      end

      # Shape-stable initialization of ALL instance variables in one fixed order!
      def initialize(doc, raw_input, url, explicit_encoding, options_int, is_fragment)
        @doc               = doc
        @raw_input         = raw_input
        @url               = url
        @explicit_encoding = explicit_encoding
        @options           = options_int
        @recover           = (options_int & OPT_RECOVER) != 0
        @noblanks          = (options_int & OPT_NOBLANKS) != 0
        @nocdata           = (options_int & OPT_NOCDATA) != 0
        @noimplied         = is_fragment || (options_int & OPT_NOIMPLIED) != 0
        @max_depth         = (options_int & OPT_HUGE) != 0 ? MAX_DEPTH_HUGE : MAX_DEPTH
        @is_fragment       = is_fragment

        @str               = ""
        @len               = 0
        @pos               = 0
        @line              = 1
        @line_start        = 0
        @next_nl           = 0
        @next_amp          = 0
        @next_cr           = 0
        @has_nul           = false

        @elem_stack        = []
        @tag_id_stack      = []
        @depth             = 0
        @top_tag_id        = TAG_UNKNOWN
        @in_body           = is_fragment
        @seen_head         = is_fragment
        @seen_body         = is_fragment
        @has_doctype       = false
        @can_merge_text    = 0

        # Per-parse pools for non-standard tag/attr names only (rare)
        @extra_tags        = nil
        @extra_attrs       = nil
        @error_start_count = doc.errors.length
      end

      def parse_document
        prepare_input(@raw_input, @explicit_encoding)

        unless @noimplied
          # Default HTML 4.0 Transitional DTD unless document supplies its own DOCTYPE
          parse_loop(@doc)
          unless @has_doctype
            dtd = XML::DTD._fast_new(@doc, "html", DEFAULT_DTD_EXTERNAL_ID, DEFAULT_DTD_SYSTEM_ID)
            @doc._internal_subset = dtd
            prepend_doctype_to_doc(dtd)
          end
        else
          parse_loop(@doc)
        end

        check_strict_errors! unless @recover
        @doc
      end

      def parse_fragment_into(wrapper)
        prepare_input(@raw_input, @explicit_encoding)
        return if @len == 0

        @elem_stack[0]   = wrapper
        @tag_id_stack[0] = TAG_UNKNOWN
        @depth           = 1
        @top_tag_id      = TAG_UNKNOWN
        @in_body         = true

        parse_loop(wrapper)
        check_strict_errors! unless @recover
      end

      private

      def prepend_doctype_to_doc(dtd)
        first = @doc._first_child
        if first
          dtd._parent = @doc
          dtd._next_sibling = first
          first._prev_sibling = dtd
          @doc._first_child = dtd
        else
          @doc._append_child_fast(dtd)
        end
      end

      def check_strict_errors!
        errs = @doc.errors
        return if errs.length <= @error_start_count

        first_err = errs[@error_start_count]
        msg = "Parser without recover option encountered error or warning: #{first_err}"
        raise XML::SyntaxError.new(msg)
      end

      def record_error(message, code = nil, domain = 5, level = 2)
        err = XML::SyntaxError.new(
          message,
          domain: domain,
          code: code,
          level: level,
          file: @url,
          line: @line,
          column: @pos - @line_start + 1,
        )
        @doc.errors << err
        err
      end

      def sniff_meta_charset(bytes, limit)
        raw = bytes.b
        head = limit < raw.bytesize ? raw.byteslice(0, limit) : raw
        return nil unless head.byteindex("<")

        scan_str = head.byteindex("<!--") ? head.gsub(/<!--.*?(-->|\z)/m, "") : head
        scan_str.scan(/<meta\b([^>]*)>/im) do |m|
          attrs = m[0]
          charset = nil
          is_ct = false
          content = nil
          attrs.scan(/([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`\/]+))/) do |k, v1, v2, v3|
            v = v1 || v2 || v3
            if k.casecmp?("charset")
              charset ||= v
            elsif k.casecmp?("http-equiv")
              is_ct = true if v.casecmp?("content-type")
            elsif k.casecmp?("content")
              content ||= v
            end
          end
          if charset && !charset.empty?
            return charset.force_encoding(Encoding::UTF_8)
          elsif is_ct && content && (cs = content.match(/charset\s*=\s*([\w.-]+)/i))
            return cs[1].force_encoding(Encoding::UTF_8)
          end
        end
        nil
      end

      def prepare_input(input, explicit_enc)
        return if input.nil? || input.bytesize == 0

        in_len = input.bytesize
        b0 = input.getbyte(0)

        # Ultra-fast zero-copy path for UTF-8 / US-ASCII strings with explicit UTF-8 encoding and no BOM
        if explicit_enc && b0 != 0xEF && b0 != 0xFF && b0 != 0xFE && b0 != 0
          enc = input.encoding
          if (enc == Encoding::UTF_8 || enc == Encoding::US_ASCII) &&
              (explicit_enc == "UTF-8" || explicit_enc == "utf-8")
            @doc._encoding = "UTF-8" unless @is_fragment
            if input.valid_encoding?
              @str = (enc == Encoding::UTF_8) ? input : input.dup.force_encoding(Encoding::UTF_8)
              @len = in_len
              @pos = 0
              @has_nul = !@str.byteindex("\0").nil?
              return
            else
              record_error("Invalid bytes in character encoding", 81, 5, 2)
              @str = Nokogiri::EncodingHandler.scrub_utf8_per_byte(input)
              @len = @str.bytesize
              @pos = 0
              @has_nul = !@str.byteindex("\0").nil?
              return
            end
          end
        end

        # General encoding / BOM / meta-sniffing / transcoding path
        has_explicit = !explicit_enc.nil? && !explicit_enc.empty?
        source_enc = nil
        if has_explicit
          enc_str = explicit_enc.to_s
          @doc._encoding = (enc_str.casecmp?("utf-8") || enc_str.casecmp?("utf8")) ? "UTF-8" : enc_str unless @is_fragment
          source_enc = Nokogiri::EncodingHandler.resolve_encoding(explicit_enc)
        end

        # Only detect/strip BOM when no explicit encoding was given, or when the BOM matches source_enc
        bom_skip = 0
        bom_enc = nil
        if b0 == 0xEF && in_len >= 3 && input.getbyte(1) == 0xBB && input.getbyte(2) == 0xBF
          if !has_explicit || source_enc == Encoding::UTF_8
            bom_enc = Encoding::UTF_8
            bom_skip = 3
          end
        elsif b0 == 0xFF && in_len >= 2 && input.getbyte(1) == 0xFE
          if in_len >= 4 && input.getbyte(2) == 0 && input.getbyte(3) == 0
            if !has_explicit || source_enc == Encoding::UTF_32LE || source_enc == Encoding::UTF_32
              bom_enc = Encoding::UTF_32LE
              bom_skip = 4
            end
          elsif !has_explicit || source_enc == Encoding::UTF_16LE || source_enc == Encoding::UTF_16
            bom_enc = Encoding::UTF_16LE
            bom_skip = 2
          end
        elsif b0 == 0xFE && in_len >= 2 && input.getbyte(1) == 0xFF
          if !has_explicit || source_enc == Encoding::UTF_16BE || source_enc == Encoding::UTF_16
            bom_enc = Encoding::UTF_16BE
            bom_skip = 2
          end
        elsif b0 == 0 && in_len >= 4 && input.getbyte(1) == 0 && input.getbyte(2) == 0xFE && input.getbyte(3) == 0xFF
          if !has_explicit || source_enc == Encoding::UTF_32BE || source_enc == Encoding::UTF_32
            bom_enc = Encoding::UTF_32BE
            bom_skip = 4
          end
        end

        work = bom_skip > 0 ? input.byteslice(bom_skip, in_len - bom_skip) : input

        if has_explicit
          # source_enc already resolved above
        elsif bom_enc
          source_enc = bom_enc
        else
          work_bin = work.b
          first_high = work_bin.index(/[^\x00-\x7F]/n)
          meta_enc = @is_fragment ? nil : sniff_meta_charset(work_bin, first_high || work_bin.bytesize)
          if meta_enc
            resolved = Nokogiri::EncodingHandler.resolve_encoding(meta_enc)
            if resolved
              @doc._encoding = meta_enc
              # Per WHATWG / libxml2 2.15 HTML4 meta-charset decoding, ISO-8859-1 maps to Windows-1252
              source_enc = (resolved == Encoding::ISO_8859_1) ? Encoding::Windows_1252 : resolved
            else
              record_error("Unsupported encoding #{meta_enc}", 32, 1, 2)
            end
          end

          if source_enc.nil?
            if first_high.nil?
              @str = (work.encoding == Encoding::UTF_8) ? work : work_bin.dup.force_encoding(Encoding::UTF_8)
              @len = @str.bytesize
              @pos = 0
              @has_nul = !@str.byteindex("\0").nil?
              return
            else
              @doc._encoding = "windows-1252" unless @is_fragment
              @str = transcode_to_utf8(work_bin, Encoding::Windows_1252)
              @len = @str.bytesize
              @pos = 0
              @has_nul = !@str.byteindex("\0").nil?
              return
            end
          end
        end

        if source_enc == Encoding::US_ASCII
          work_bin = work.b
          first_high = work_bin.index(/[^\x00-\x7F]/n)
          if first_high
            record_error("Invalid bytes in character encoding", 81, 8, 3)
            @str = work_bin.byteslice(0, first_high).force_encoding(Encoding::UTF_8)
          else
            @str = (work.encoding == Encoding::UTF_8) ? work : work_bin.dup.force_encoding(Encoding::UTF_8)
          end
          @len = @str.bytesize
          @pos = 0
        elsif source_enc && source_enc != Encoding::UTF_8
          @str = transcode_to_utf8(work, source_enc)
          @len = @str.bytesize
          @pos = 0
        else
          s = work.encoding == Encoding::UTF_8 ? work : work.b.dup.force_encoding(Encoding::UTF_8)
          unless s.valid_encoding?
            record_error("Invalid bytes in character encoding", 81, 5, 2)
            s = Nokogiri::EncodingHandler.scrub_utf8_per_byte(s)
          end
          @str = s
          @len = s.bytesize
          @pos = 0
        end
        @has_nul = !@str.byteindex("\0").nil?
      end

      def transcode_to_utf8(bytes, source_enc)
        s = (bytes.encoding == source_enc) ? bytes : bytes.dup.force_encoding(source_enc)
        if s.valid_encoding?
          s.encode(Encoding::UTF_8)
        else
          record_error("Invalid bytes in character encoding", 81, 8, 3)
          s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        end
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
        record_error("Invalid bytes in character encoding", 81, 8, 3)
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue Encoding::ConverterNotFoundError => e
        record_error("Encoding conversion error: #{e.message}", 32, 1, 1)
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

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

      # Main ZJIT-optimized scanning loop (SIMD @next_nl and @next_amp cursors -> zero byte-by-byte text/attr scans!)
      def parse_loop(root_parent)
        str = @str
        len = @len
        table = CHAR_CLASS
        @next_nl = str.byteindex("\n") || len
        @next_amp = str.byteindex("&") || len
        @next_cr = str.byteindex("\r") || len

        parent = root_parent
        while @pos < len
          parent = parse_chunk(parent, str, len, table)
        end
        parent
      end

      def parse_chunk(parent, str, len, table)
        indents = INDENT_STRINGS
        budget = 256
        while @pos < len && budget > 0
          budget -= 1
          pos = @pos
          b = str.getbyte(pos)

          if b == 60 # '<'
            advance_line_to(pos) if @next_nl < pos
            if pos + 1 >= len
              # Trailing lone '<' treated as text
              parent = ensure_body_for_text(parent) unless @in_body
              merge_or_append_text(parent, "<", @line)
              @pos = len
              break
            end

            b1 = str.getbyte(pos + 1)
            if (table[b1] & MASK_TAG_START) != 0
              @pos = pos + 1
              @can_merge_text = 0
              parent = parse_start_tag(parent)
            elsif b1 == 47 # '</'
              @pos = pos + 2
              @can_merge_text = 0
              parent = parse_end_tag(parent)
            elsif b1 == 33 # '<!'
              parent = parse_bang(parent, pos)
            elsif b1 == 63 # '<?'
              @can_merge_text = 0
              parse_pi(parent, pos)
            else
              # Ill-formed '<' followed by non-tag char (e.g. "this < that"): literal text!
              parent = ensure_body_for_text(parent) unless @in_body
              merge_or_append_text(parent, "<", @line)
              @can_merge_text = 1
              @pos = pos + 1
            end
          else
            # Leap to next '<' via SIMD memchr (`byteindex`)
            lt = str.byteindex("<", pos)
            text_end = lt || len
            text_len = text_end - pos
            advance_line_to(pos) if @next_nl < pos
            start_line = @line

            # Fast path for indentation whitespace "\n"+spaces, "\r\n"+spaces, "\n"+tabs (0 String allocs!)
            if b == 10 && text_len <= 17 # '\n'
              if text_len == 1
                @pos = text_end
                if @depth > 0
                  unless @noblanks
                    if @can_merge_text != 0
                      merge_or_append_text(parent, indents[0], start_line)
                    else
                      parent._link_text_child(@doc, indents[0], start_line)
                    end
                  end
                end
                next
              end
              b_next = str.getbyte(pos + 1)
              if b_next == 32 # ' '
                j = pos + 2
                only_spaces = true
                while j < text_end
                  if str.getbyte(j) != 32
                    only_spaces = false
                    break
                  end
                  j += 1
                end
                if only_spaces
                  @pos = text_end
                  if @depth > 0
                    unless @noblanks
                      if @can_merge_text != 0
                        merge_or_append_text(parent, indents[text_len - 1], start_line)
                      else
                        parent._link_text_child(@doc, indents[text_len - 1], start_line)
                      end
                    end
                  end
                  next
                end
              elsif b_next == 9 && text_len <= 9 # '\t'
                j = pos + 2
                only_tabs = true
                while j < text_end
                  if str.getbyte(j) != 9
                    only_tabs = false
                    break
                  end
                  j += 1
                end
                if only_tabs
                  @pos = text_end
                  if @depth > 0
                    unless @noblanks
                      if @can_merge_text != 0
                        merge_or_append_text(parent, TAB_INDENT_STRINGS[text_len - 1], start_line)
                      else
                        parent._link_text_child(@doc, TAB_INDENT_STRINGS[text_len - 1], start_line)
                      end
                    end
                  end
                  next
                end
              end
            elsif b == 13 && text_len >= 2 && text_len <= 18 && str.getbyte(pos + 1) == 10 # '\r\n'
              j = pos + 2
              only_spaces = true
              while j < text_end
                if str.getbyte(j) != 32
                  only_spaces = false
                  break
                end
                j += 1
              end
              if only_spaces
                @pos = text_end
                if @depth > 0
                  unless @noblanks
                    if @can_merge_text != 0
                      merge_or_append_text(parent, indents[text_len - 2], start_line)
                    else
                      parent._link_text_child(@doc, indents[text_len - 2], start_line)
                    end
                  end
                end
                next
              end
            end

            if @depth == 0
              # Outside any element: skip leading/pure whitespace; non-whitespace opens implicit <html><body>
              i = pos
              while i < text_end && (table[str.getbyte(i)] & MASK_WS) != 0
                i += 1
              end
              if i >= text_end
                @pos = text_end
                next
              end
              pos = i
              text_len = text_end - pos
              parent = ensure_body_for_text(parent)
              @next_amp = str.byteindex("&", pos) || len if @next_amp < pos
              raw = if @next_amp < text_end
                if @noblanks
                  decode_html_entities_noblanks(str, pos, text_end, @next_amp)
                else
                  Html4Parser.decode_html_entities_slice(str, pos, text_end, @next_amp)
                end
              else
                str.byteslice(pos, text_len)
              end
              @next_cr = str.byteindex("\r", pos) || len if @next_cr < pos
              if @next_cr < text_end
                raw = normalize_cr(raw)
              end
              raw = raw.delete("\0") if @has_nul && raw.byteindex("\0")
              @pos = text_end
              if @can_merge_text != 0
                merge_or_append_text(parent, raw, start_line)
              elsif !raw.empty?
                parent._link_text_child(@doc, raw, start_line)
              end
            else
              if @noblanks
                i = pos
                all_ws = true
                while i < text_end
                  if (table[str.getbyte(i)] & MASK_WS) == 0
                    all_ws = false
                    break
                  end
                  i += 1
                end
                if all_ws
                  @pos = text_end
                  next
                end
              end

              # libxml2 emits leading whitespace in <head>/<html> before opening the implicit body.
              unless @in_body
                if @top_tag_id == TAG_HEAD || @top_tag_id == TAG_HTML
                  i = pos
                  while i < text_end && (table[str.getbyte(i)] & MASK_WS) != 0
                    i += 1
                  end
                  if i < text_end
                    if i > pos && !@noblanks
                      leading = str.byteslice(pos, i - pos)
                      leading = normalize_cr(leading) if leading.byteindex("\r")
                      leading = leading.delete("\0") if @has_nul && leading.byteindex("\0")
                      merge_or_append_text(parent, leading, start_line) unless leading.empty?
                    end
                    pos = i
                    text_len = text_end - pos
                    parent = ensure_body_for_text(parent)
                  end
                end
              end

              @pos = text_end
              @next_amp = str.byteindex("&", pos) || len if @next_amp < pos
              raw = if @next_amp < text_end
                if @noblanks
                  decode_html_entities_noblanks(str, pos, text_end, @next_amp)
                else
                  Html4Parser.decode_html_entities_slice(str, pos, text_end, @next_amp)
                end
              else
                str.byteslice(pos, text_len)
              end
              @next_cr = str.byteindex("\r", pos) || len if @next_cr < pos
              if @next_cr < text_end
                raw = normalize_cr(raw)
              end
              raw = raw.delete("\0") if @has_nul && raw.byteindex("\0")
              if @can_merge_text != 0
                merge_or_append_text(parent, raw, start_line)
              elsif !raw.empty?
                parent._link_text_child(@doc, raw, start_line)
              end
            end
          end
        end
        parent
      end

      def decode_html_entities_noblanks(str, pos, text_end, first_amp)
        # In libxml2 HTML4 with NOBLANKS, each decoded entity flushes surrounding text chunks;
        # whitespace-only chunks before/between/after entities are dropped by areBlanks.
        table = CHAR_CLASS
        out = String.new(capacity: text_end - pos, encoding: Encoding::UTF_8)
        cur = pos
        amp = first_amp
        while amp && amp < text_end
          # Look ahead to check if `&...` is an actual entity
          seg_end = amp + 1
          if seg_end < text_end
            b1 = str.getbyte(seg_end)
            if b1 == 35 # '#'
              seg_end += 1
              if seg_end < text_end && (str.getbyte(seg_end) == 120 || str.getbyte(seg_end) == 88)
                seg_end += 1
                seg_end += 1 while seg_end < text_end && (
                  (c = str.getbyte(seg_end); (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102)))
              else
                seg_end += 1 while seg_end < text_end && (c = str.getbyte(seg_end); c >= 48 && c <= 57)
              end
              seg_end += 1 if seg_end < text_end && str.getbyte(seg_end) == 59
            else
              seg_end += 1 while seg_end < text_end && (
                (c = str.getbyte(seg_end); (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)))
              seg_end += 1 if seg_end < text_end && str.getbyte(seg_end) == 59
            end
          end

          decoded = Html4Parser.decode_html_entities_slice(str, amp, seg_end, amp)
          raw_ent = str.byteslice(amp, seg_end - amp)
          if decoded != raw_ent
            # Flush preceding plain text; only drop leading whitespace before first content
            if amp > cur
              drop = false
              if out.empty?
                drop = true
                k = cur
                while k < amp
                  if (table[str.getbyte(k)] & MASK_WS) == 0
                    drop = false
                    break
                  end
                  k += 1
                end
              end
              out << str.byteslice(cur, amp - cur) unless drop
            end
            out << decoded
            cur = seg_end
            amp = str.byteindex("&", cur)
          else
            amp = str.byteindex("&", amp + 1)
          end
        end

        if cur < text_end
          all_ws = true
          k = cur
          while k < text_end
            if (table[str.getbyte(k)] & MASK_WS) == 0
              all_ws = false
              break
            end
            k += 1
          end
          out << str.byteslice(cur, text_end - cur) unless all_ws
        end
        out
      end

      def append_text_node(parent, text, line)
        if @can_merge_text != 0
          merge_or_append_text(parent, text, line)
        else
          parent._link_text_child(@doc, text, line)
        end
      end

      def merge_or_append_text(parent, text, line)
        last = parent._last_child
        if XML::Text === last
          content = last._content
          if content.frozen?
            last._content = (+content) << text
          else
            content << text
          end
        else
          parent._link_text_child(@doc, text, line)
        end
      end

      def push_implicit(parent, name, tag_id, line)
        elem = XML::Element._fast_new(@doc, name, line)
        parent._append_child_fast(elem)
        @elem_stack[@depth]   = elem
        @tag_id_stack[@depth] = tag_id
        @depth += 1
        @top_tag_id = tag_id
        @seen_head = true if tag_id == TAG_HEAD
        if tag_id == TAG_BODY || tag_id == TAG_FRAMESET
          @in_body = true
          @seen_body = true
        end
        elem
      end

      def pop_one
        @depth -= 1
        if @depth > 0
          @top_tag_id = @tag_id_stack[@depth - 1]
          @elem_stack[@depth - 1]
        else
          @top_tag_id = TAG_UNKNOWN
          @in_body = false
          @doc
        end
      end

      def ensure_body_for_text(parent)
        return parent if @noimplied || @in_body

        if @depth == 0
          h = push_implicit(@doc, "html", TAG_HTML, @line)
          @seen_body ? h : push_implicit(h, "body", TAG_BODY, @line)
        elsif @top_tag_id == TAG_HEAD
          parent = pop_one
          @seen_body ? parent : push_implicit(parent, "body", TAG_BODY, @line)
        elsif @top_tag_id == TAG_HTML
          @seen_body ? parent : push_implicit(parent, "body", TAG_BODY, @line)
        else
          parent
        end
      end

      def ensure_implicit_structure(parent, tag_id, flags, line)
        return parent if @noimplied

        if @depth == 0
          if tag_id == TAG_HTML
            return @doc
          elsif tag_id == TAG_HEAD || tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            return push_implicit(@doc, "html", TAG_HTML, line)
          elsif (flags & FLAG_HEAD_ELEM) != 0
            h = push_implicit(@doc, "html", TAG_HTML, line)
            return (@seen_head || @seen_body) ? h : push_implicit(h, "head", TAG_HEAD, line)
          else
            h = push_implicit(@doc, "html", TAG_HTML, line)
            return @seen_body ? h : push_implicit(h, "body", TAG_BODY, line)
          end
        end

        if @top_tag_id == TAG_HTML
          if tag_id == TAG_HEAD || tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            return parent
          elsif (flags & FLAG_HEAD_ELEM) != 0
            return (@seen_head || @seen_body) ? parent : push_implicit(parent, "head", TAG_HEAD, line)
          else
            return @seen_body ? parent : push_implicit(parent, "body", TAG_BODY, line)
          end
        end

        if @top_tag_id == TAG_HEAD
          if (flags & FLAG_HEAD_ELEM) != 0 || tag_id == TAG_NOSCRIPT || tag_id == TAG_OBJECT || tag_id == TAG_UNKNOWN
            return parent
          elsif tag_id == TAG_BODY || tag_id == TAG_FRAMESET
            return pop_one
          else
            parent = pop_one
            return @seen_body ? parent : push_implicit(parent, "body", TAG_BODY, line)
          end
        end

        parent
      end

      # Auto-close open elements per libxml2 HTML4 rules.
      # Returns new parent, or `nil` if the duplicate tag (e.g. second <html>/<body>/<head>) should be skipped.
      def handle_autoclose(parent, tag_id, flags)
        tflags = TAG_FLAGS
        ids    = @tag_id_stack
        min_d  = @is_fragment ? 1 : 0

        # Structural duplicate guards
        if tag_id == TAG_HTML
          return nil if @depth > min_d && ids[min_d] == TAG_HTML
          return parent
        elsif tag_id == TAG_BODY
          # If <body> is already open on stack, ignore duplicate <body>
          i = @depth - 1
          while i >= min_d
            return nil if ids[i] == TAG_BODY
            i -= 1
          end
          parent = pop_one if @top_tag_id == TAG_HEAD
          return parent
        elsif tag_id == TAG_HEAD
          # Ignore duplicate <head> if <head> or <body> is already open
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            return nil if tid == TAG_HEAD || tid == TAG_BODY
            i -= 1
          end
          return parent
        end

        # Block element closing an open <p> (per libxml2 HTMLparser.c htmlAutoClose:
        # <p> on top closes for any FLAG_CLOSES_P; walking past inline tags like <b>/<i>/<u>
        # only happens for tags that also auto-close those inline tags: <p>, <td>, <th>, <center>).
        if (flags & FLAG_CLOSES_P) != 0
          if @top_tag_id == TAG_P
            parent = pop_one
          elsif tag_id == TAG_P || tag_id == TAG_TD || tag_id == TAG_TH || tag_id == TAG_CENTER
            i = @depth - 1
            while i >= min_d
              tid = ids[i]
              if tid == TAG_P
                while @depth > i
                  parent = pop_one
                end
                break
              end
              break if (tflags[tid] & FLAG_BLOCK_BOUNDARY) != 0
              i -= 1
            end
          end
        end

        # Element-specific auto-close rules
        if tag_id == TAG_LI
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            if tid == TAG_LI
              while @depth > i
                parent = pop_one
              end
              break
            end
            break if tid == TAG_UL || tid == TAG_OL || tid == TAG_DIR || tid == TAG_MENU || tid == TAG_TABLE || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_DT
          parent = pop_one while @depth > min_d && @top_tag_id == TAG_DD
        elsif tag_id == TAG_DD
          parent = pop_one while @depth > min_d && @top_tag_id == TAG_DT
        elsif tag_id == TAG_OPTION
          parent = pop_one if @top_tag_id == TAG_OPTION
        elsif tag_id == TAG_OPTGROUP
          parent = pop_one if @top_tag_id == TAG_OPTION
          parent = pop_one if @top_tag_id == TAG_OPTGROUP
        elsif tag_id == TAG_TD || tag_id == TAG_TH
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            if tid == TAG_TD || tid == TAG_TH
              while @depth > i
                parent = pop_one
              end
              break
            end
            break if tid == TAG_TR || tid == TAG_TABLE || tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_TR
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            if tid == TAG_TR || tid == TAG_TD || tid == TAG_TH || tid == TAG_COLGROUP || tid == TAG_CAPTION
              while @depth > i
                parent = pop_one
              end
              i = @depth - 1
              next
            end
            break if tid == TAG_TABLE || tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_THEAD || tag_id == TAG_TBODY || tag_id == TAG_TFOOT
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            if tid == TAG_THEAD || tid == TAG_TBODY || tid == TAG_TFOOT || tid == TAG_TR || tid == TAG_TD || tid == TAG_TH || tid == TAG_COLGROUP || tid == TAG_CAPTION
              while @depth > i
                parent = pop_one
              end
              i = @depth - 1
              next
            end
            break if tid == TAG_TABLE || tid == TAG_BODY
            i -= 1
          end
        elsif tag_id == TAG_COLGROUP || tag_id == TAG_CAPTION
          parent = pop_one if @top_tag_id == TAG_COLGROUP || @top_tag_id == TAG_CAPTION
        elsif tag_id == TAG_A
          i = @depth - 1
          while i >= min_d
            tid = ids[i]
            if tid == TAG_A
              while @depth > i
                parent = pop_one
              end
              break
            end
            break if tid == TAG_TABLE || tid == TAG_BODY || tid == TAG_TD || tid == TAG_TH
            i -= 1
          end
        end

        parent
      end

      def parse_start_tag(parent)
        str   = @str
        len   = @len
        table = CHAR_CLASS
        lower = LOWER_BYTE
        start_line = @line

        # Scan and ASCII-lowercase tag name with Fixnum packing (0 String allocs for all standard HTML tags!)
        pos = @pos
        start = pos
        key1 = 1
        key2 = 1
        while pos < len
          b = str.getbyte(pos)
          break if (table[b] & MASK_TAG_CHAR) == 0
          lb = lower[b]
          off = pos - start
          if off < 7
            key1 = (key1 << 8) | lb
          elsif off < 14
            key2 = (key2 << 8) | lb
          end
          pos += 1
        end
        @pos = pos
        nlen = pos - start

        # Ultra-fast inline Fixnum dispatch for top HTML tags (0 Hash lookups!), single-Hash fallback
        if nlen <= 7
          if key1 == KEY_SPAN
            tag_name = "span"; tag_id = TAG_SPAN; flags = 0
          elsif key1 == KEY_BR
            tag_name = "br"; tag_id = TAG_BR; flags = FLAG_VOID
          elsif key1 == KEY_A
            tag_name = "a"; tag_id = TAG_A; flags = FLAG_AUTOCLOSE_SPECIAL | FLAG_OPEN_CLOSABLE
          elsif key1 == KEY_P
            tag_name = "p"; tag_id = TAG_P; flags = FLAG_CLOSES_P | FLAG_OPEN_CLOSABLE
          elsif key1 == KEY_LI
            tag_name = "li"; tag_id = TAG_LI; flags = FLAG_CLOSES_P | FLAG_AUTOCLOSE_SPECIAL | FLAG_OPEN_CLOSABLE | FLAG_BLOCK_BOUNDARY
          elsif key1 == KEY_DIV
            tag_name = "div"; tag_id = TAG_DIV; flags = FLAG_CLOSES_P | FLAG_BLOCK_BOUNDARY
          elsif key1 == KEY_TD
            tag_name = "td"; tag_id = TAG_TD; flags = FLAG_CLOSES_P | FLAG_AUTOCLOSE_SPECIAL | FLAG_OPEN_CLOSABLE | FLAG_BLOCK_BOUNDARY
          elsif key1 == KEY_TR
            tag_name = "tr"; tag_id = TAG_TR; flags = FLAG_CLOSES_P | FLAG_AUTOCLOSE_SPECIAL | FLAG_OPEN_CLOSABLE | FLAG_BLOCK_BOUNDARY
          elsif key1 == KEY_LINK
            tag_name = "link"; tag_id = TAG_LINK; flags = FLAG_VOID | FLAG_HEAD_ELEM
          elsif key1 == KEY_H2
            tag_name = "h2"; tag_id = TAG_H2; flags = FLAG_CLOSES_P
          elsif key1 == KEY_IMG
            tag_name = "img"; tag_id = TAG_IMG; flags = FLAG_VOID
          elsif (entry = PACKED_TAG_ENTRY[key1])
            tag_name = entry[0]; tag_id = entry[1]; flags = entry[2]
          else
            tag_name = intern_extra_tag(start, nlen); tag_id = TAG_UNKNOWN; flags = 0
          end
        elsif nlen <= 14
          sub = PACKED_TAG_ENTRY2[key1]
          if sub && (entry = sub[key2])
            tag_name = entry[0]; tag_id = entry[1]; flags = entry[2]
          else
            tag_name = intern_extra_tag(start, nlen); tag_id = TAG_UNKNOWN; flags = 0
          end
        else
          tag_name = intern_extra_tag(start, nlen); tag_id = TAG_UNKNOWN; flags = 0
        end

        # Fast-scan attributes directly into flat stride-4 array (nil if no attributes!)
        attrs_arr = nil
        self_closing = false
        tag_closed = false

        while @pos < len
          pos = @pos
          b = str.getbyte(pos)
          while (table[b] & MASK_WS) != 0
            pos += 1
            break if pos >= len
            b = str.getbyte(pos)
          end
          @pos = pos
          break if pos >= len

          if b == 62 # '>'
            @pos = pos + 1
            tag_closed = true
            break
          elsif b == 47 # '/'
            if pos + 1 < len && str.getbyte(pos + 1) == 62 # '/>'
              @pos = pos + 2
              self_closing = true
              tag_closed = true
              break
            else
              @pos = pos + 1
              next
            end
          end

          # Scan attribute name (lowercased + packed Fixnum lookup)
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
          @pos = pos
          alen = pos - astart
          if alen == 0
            # Unexpected '=' or stray char
            @pos = pos + 1
            next
          end

          if alen <= 7
            attr_name = if akey1 == KEY_CLASS
              "class"
            elsif akey1 == KEY_HREF
              "href"
            elsif akey1 == KEY_STYLE
              "style"
            elsif akey1 == KEY_TITLE
              "title"
            elsif akey1 == KEY_ID
              "id"
            elsif akey1 == KEY_SRC
              "src"
            elsif akey1 == KEY_REL
              "rel"
            elsif akey1 == KEY_TYPE
              "type"
            else
              PACKED_ATTR_NAME[akey1] || intern_extra_attr(astart, alen)
            end
          elsif alen <= 14
            asub = PACKED_ATTR_NAME2[akey1]
            attr_name = (asub && asub[akey2]) || intern_extra_attr(astart, alen)
          else
            attr_name = intern_extra_attr(astart, alen)
          end

          # Skip whitespace after attribute name
          while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
            pos += 1
          end
          @pos = pos

          # Check for '='
          if pos < len && str.getbyte(pos) == 61 # '='
            pos += 1
            while pos < len && (table[str.getbyte(pos)] & MASK_WS) != 0
              pos += 1
            end
            @pos = pos

            if pos >= len
              attr_val = ""
            else
              q = str.getbyte(pos)
              if q == 34 || q == 39 # '"' or "'"
                vstart = pos + 1
                qend = str.byteindex(q == 34 ? '"' : "'", vstart)
                if qend
                  vend = qend
                  @pos = qend + 1
                else
                  record_error("AttValue: #{q == 34 ? '"' : "'"} expected")
                  vend = len
                  @pos = len
                end
              elsif q == 62 # '>' immediately after '='
                vstart = pos
                vend = pos
              else
                # Unquoted attribute value
                vstart = pos
                while pos < len && (table[str.getbyte(pos)] & MASK_UNQUOTED_STOP) == 0
                  pos += 1
                end
                vend = pos
                @pos = pos
              end

              if vend > vstart
                @next_amp = str.byteindex("&", vstart) || len if @next_amp < vstart
                attr_val = if @next_amp < vend
                  Html4Parser.decode_html_entities_slice(str, vstart, vend, @next_amp, true)
                else
                  str.byteslice(vstart, vend - vstart)
                end
                @next_cr = str.byteindex("\r", vstart) || len if @next_cr < vstart
                if @next_cr < vend
                  attr_val = normalize_cr(attr_val)
                end
                attr_val = replace_nul(attr_val) if @has_nul
              else
                attr_val = ""
              end
            end
          else
            # Boolean / valueless attribute
            attr_val = BOOLEAN_ATTRS[attr_name]
          end

          # Append to flat stride-4 attribute array (ignoring duplicate attr names, keeping first)
          if attrs_arr
            dup_found = false
            di = 0
            dlen = attrs_arr.length
            while di < dlen
              if attrs_arr[di] == attr_name
                dup_found = true
                break
              end
              di += 4
            end
            attrs_arr << attr_name << attr_val << nil << nil unless dup_found
          else
            attrs_arr = [attr_name, attr_val, nil, nil]
          end
        end

        # Unclosed start tag hitting EOF before '>' is discarded (matches libxml2 2.15+ / WHATWG)
        unless tag_closed
          parent = ensure_implicit_structure(parent, tag_id, flags, start_line) unless @in_body
          return parent
        end

        # Implicit structure & auto-close (O(1) fast path when inside body!)
        tflags = TAG_FLAGS

        if @in_body
          if (flags & FLAG_AUTOCLOSE_SPECIAL) != 0 || (tflags[@top_tag_id] & FLAG_OPEN_CLOSABLE) != 0
            new_parent = handle_autoclose(parent, tag_id, flags)
            return parent if new_parent.nil? # Duplicate <html>/<body>/<head> ignored
            parent = new_parent
          end
        else
          parent = ensure_implicit_structure(parent, tag_id, flags, start_line)
          if @depth > 0 && ((flags & FLAG_AUTOCLOSE_SPECIAL) != 0 || (tflags[@top_tag_id] & FLAG_OPEN_CLOSABLE) != 0)
            new_parent = handle_autoclose(parent, tag_id, flags)
            return parent if new_parent.nil?
            parent = new_parent
          end
        end

        if @depth >= @max_depth
          record_error("Excessive depth in document: #{@max_depth}, use XML_PARSE_HUGE option", 114, 1, 3)
          @pos = @len
          return parent
        end

        if @depth == 0
          elem = XML::Element._fast_new(@doc, tag_name, start_line)
          elem._attrs = attrs_arr if attrs_arr
          @doc._append_child_fast(elem)
        else
          elem = parent._link_elem_child(@doc, tag_name, attrs_arr, start_line)
        end

        # Void elements never push onto stack
        if (flags & FLAG_VOID) != 0
          return parent
        end

        # Raw text (<script>, <style>, ...) or RCDATA (<title>, <textarea>)
        if (flags & (FLAG_RAW_TEXT | FLAG_RCDATA)) != 0
          return parent if self_closing
          parse_raw_text_element(elem, tag_name, (flags & FLAG_RCDATA) != 0)
          return parent
        end

        # In HTML4, self-closing syntax <div/> on non-void elements: libxml2 treats `<div/>` as empty in XML-style HTML
        if self_closing
          return parent
        end

        @elem_stack[@depth]   = elem
        @tag_id_stack[@depth] = tag_id
        @depth += 1
        @top_tag_id = tag_id
        @seen_head = true if tag_id == TAG_HEAD
        if tag_id == TAG_BODY || tag_id == TAG_FRAMESET
          @in_body = true
          @seen_body = true
        end
        elem
      end

      def parse_raw_text_element(elem, tag_name, decode_entities)
        str = @str
        len = @len
        lower = LOWER_BYTE
        table = CHAR_CLASS
        tlen = tag_name.bytesize
        content_start = @pos
        start_line = @line
        search = content_start

        close_pos = nil
        after_end = len
        script_tag = tag_name == "script"
        script_state = 0 # DATA_SCRIPT, ESC1, ESC2

        while search < len
          if script_tag && script_state == 0
            cand = str.byteindex("<", search)
            if cand
              if cand + 3 < len && str.getbyte(cand + 1) == 33 &&
                  str.getbyte(cand + 2) == 45 && str.getbyte(cand + 3) == 45
                script_state = 1
                search = cand + 4
                next
              elsif str.getbyte(cand + 1) != 47
                search = cand + 1
                next
              end
            end
          elsif script_tag
            cand = str.byteindex("<", search)
            dash = str.byteindex("-", search)
            if dash && (cand.nil? || dash < cand)
              if dash + 2 < len && str.getbyte(dash + 1) == 45 && str.getbyte(dash + 2) == 62
                script_state = 0
                search = dash + 3
              else
                search = dash + 1
              end
              next
            end
          else
            cand = str.byteindex("</", search)
          end
          break unless cand

          solidus = str.getbyte(cand + 1) == 47
          name_pos = cand + (solidus ? 2 : 1)
          if name_pos + tlen <= len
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
              after_name = name_pos + tlen
              if after_name >= len
                if script_tag && !solidus && script_state == 1
                  script_state = 2
                  search = after_name
                  next
                elsif script_tag && solidus && script_state == 2
                  script_state = 1
                  search = after_name
                  next
                else
                  break
                end
              end
              ab = str.getbyte(after_name)
              if ab == 62 || (table[ab] & MASK_WS) != 0 || ab == 47
                if script_tag && !solidus && script_state == 1
                  script_state = 2
                  search = after_name
                  next
                elsif script_tag && solidus && script_state == 2
                  script_state = 1
                  search = after_name
                  next
                else
                  gt = ab == 62 ? after_name : str.byteindex(">", after_name)
                  close_pos = cand
                  after_end = gt ? gt + 1 : len
                  break
                end
              end
            end
          end
          search = cand + (solidus ? 2 : 1)
        end

        content_end = close_pos || len
        if content_end > content_start
          raw = if decode_entities
            @next_amp = str.byteindex("&", content_start) || len if @next_amp < content_start
            if @next_amp < content_end
              Html4Parser.decode_html_entities_slice(str, content_start, content_end, @next_amp)
            else
              str.byteslice(content_start, content_end - content_start)
            end
          else
            str.byteslice(content_start, content_end - content_start)
          end
          @next_cr = str.byteindex("\r", content_start) || len if @next_cr < content_start
          raw = normalize_cr(raw) if @next_cr < content_end
          raw = replace_nul(raw) if @has_nul
          if !decode_entities && !@nocdata
            elem._append_child_fast(XML::CDATA._fast_new(@doc, raw, start_line))
          else
            elem._link_text_child(@doc, raw, start_line)
          end
        end

        @pos = close_pos ? after_end : len
      end

      # Zero-allocation case-insensitive closing tag verification
      def parse_end_tag(parent)
        str   = @str
        len   = @len
        table = CHAR_CLASS
        lower = LOWER_BYTE

        pos = @pos
        if pos >= len
          # Bare "</" at EOF: emit "</" as literal text (libxml2 >= 2.14 / WHATWG)
          parent = ensure_body_for_text(parent) if @depth == 0 && !@is_fragment
          merge_or_append_text(parent, "</", @line)
          @can_merge_text = 1
          return parent
        end
        b0 = str.getbyte(pos)
        if b0 == 62 # '</>'
          @pos = pos + 1
          @can_merge_text = 1
          return parent
        elsif (table[b0] & MASK_TAG_START) == 0
          # Bogus comment for '</' followed by non-letter (e.g. '</3', '</ ') per libxml2 >= 2.14
          gt = str.byteindex(">", pos)
          content = gt ? str.byteslice(pos, gt - pos) : str.byteslice(pos, len - pos)
          @pos = gt ? gt + 1 : len
          @can_merge_text = 0
          cmt = XML::Comment._fast_new(@doc, content, @line)
          if @depth == 0
            @doc._append_child_fast(cmt)
          else
            parent._append_child_fast(cmt)
          end
          return parent
        end
        name_start = pos
        while pos < len && (table[str.getbyte(pos)] & MASK_TAG_CHAR) != 0
          pos += 1
        end
        name_len = pos - name_start
        @pos = pos

        # Skip whitespace before '>'
        while @pos < len && (table[str.getbyte(@pos)] & MASK_WS) != 0
          @pos += 1
        end

        if @pos < len && str.getbyte(@pos) == 62 # '>'
          @pos += 1
        else
          record_error("expected '>'")
          # Do not consume '<' so subsequent tags still parse
          if @pos < len && str.getbyte(@pos) != 60
            gt = str.byteindex(">", @pos)
            lt = str.byteindex("<", @pos)
            if gt && (lt.nil? || gt < lt)
              @pos = gt + 1
            elsif lt
              @pos = lt
            else
              @pos = len
            end
          end
        end

        return parent if name_len == 0

        min_depth = @is_fragment ? 1 : 0
        if @depth <= min_depth
          closing_name = lowercase_slice(name_start, name_len)
          record_error("Unexpected end tag : #{closing_name}")
          return parent
        end

        # Fast-path zero-alloc check against top of @elem_stack (inlined pop_one -> 0 calls!)
        top_idx = @depth - 1
        expected = @elem_stack[top_idx]._name
        if !@has_nul && expected.bytesize == name_len
          match = true
          k = 0
          while k < name_len
            if lower[str.getbyte(name_start + k)] != expected.getbyte(k)
              match = false
              break
            end
            k += 1
          end
          if match
            @depth = top_idx
            if top_idx > 0
              @top_tag_id = @tag_id_stack[top_idx - 1]
              return @elem_stack[top_idx - 1]
            else
              @top_tag_id = TAG_UNKNOWN
              @in_body = false
              return @doc
            end
          end
        end

        # Mismatched closing tag: search stack for a matching open element
        closing_name = lowercase_slice(name_start, name_len)
        idx = @has_nul ? top_idx : top_idx - 1
        while idx >= min_depth
          if @elem_stack[idx]._name == closing_name
            # Unwind down to and including idx
            while @depth > idx
              parent = pop_one
            end
            return parent
          end
          idx -= 1
        end

        # No matching open element found: record error and keep stack intact.
        # Since parent did not change, allow adjacent text across the ignored end tag to merge.
        record_error("Unexpected end tag : #{closing_name}")
        @can_merge_text = 1
        parent
      end

      def parse_bang(parent, pos)
        str = @str
        len = @len
        start_line = @line

        # Comment: '<!--'
        if pos + 3 < len && str.getbyte(pos + 2) == 45 && str.getbyte(pos + 3) == 45
          start = pos + 4
          if start < len && str.getbyte(start) == 62 # '<!-->' abrupt closing of empty comment
            content = ""
            @pos = start + 1
          elsif start + 1 < len && str.getbyte(start) == 45 && str.getbyte(start + 1) == 62 # '<!--->' abrupt closing of empty comment
            content = ""
            @pos = start + 2
          else
            d = str.byteindex("--", start)
            close = nil
            close_len = 0
            while d
              if d + 2 < len && str.getbyte(d + 2) == 62 # '-->'
                close = d
                close_len = 3
                break
              elsif d + 3 < len && str.getbyte(d + 2) == 33 && str.getbyte(d + 3) == 62 # '--!>'
                close = d
                close_len = 4
                break
              end
              d = str.byteindex("--", d + 1)
            end
            if close
              content = str.byteslice(start, close - start)
              @pos = close + close_len
            else
              # Trim trailing '-' / '--' / '--!' before EOF per WHATWG / libxml2 >= 2.14
              cend = len
              if cend > start && str.getbyte(cend - 1) == 33 && cend >= start + 3 &&
                  str.getbyte(cend - 2) == 45 && str.getbyte(cend - 3) == 45
                cend -= 3
              elsif cend > start && str.getbyte(cend - 1) == 45
                cend -= 1
                cend -= 1 if cend > start && str.getbyte(cend - 1) == 45
              end
              content = str.byteslice(start, cend - start)
              @pos = len
            end
          end
          @next_cr = str.byteindex("\r", start) || len if @next_cr < start
          content = normalize_cr(content) if @next_cr < @pos
          content = replace_nul(content) if @has_nul
          @can_merge_text = 0
          cmt = XML::Comment._fast_new(@doc, content, start_line)
          if @depth == 0
            @doc._append_child_fast(cmt)
          else
            parent._append_child_fast(cmt)
          end
          return parent
        end

        # DOCTYPE (case-insensitive '<!doctype')
        if pos + 9 <= len && LOWER_BYTE[str.getbyte(pos + 2)] == 100 && # 'd'
            LOWER_BYTE[str.getbyte(pos + 3)] == 111 && # 'o'
            LOWER_BYTE[str.getbyte(pos + 4)] == 99 &&  # 'c'
            LOWER_BYTE[str.getbyte(pos + 5)] == 116 && # 't'
            LOWER_BYTE[str.getbyte(pos + 6)] == 121 && # 'y'
            LOWER_BYTE[str.getbyte(pos + 7)] == 112 && # 'p'
            LOWER_BYTE[str.getbyte(pos + 8)] == 101    # 'e'
          @pos = pos + 9
          parse_doctype
          return parent
        end

        # Bogus comment / conditional HTML comment (e.g. <! comment >, <![if foo]>, <![endif]>, <![CDATA[...):
        # Per WHATWG HTML / libxml2 >= 2.14, HTML4 has no CDATA sections outside raw-text elements;
        # emit as a Comment node up to '>' (or EOF).
        gt = str.byteindex(">", pos + 2)
        content = gt ? str.byteslice(pos + 2, gt - (pos + 2)) : str.byteslice(pos + 2, len - (pos + 2))
        @pos = gt ? gt + 1 : len
        @next_cr = str.byteindex("\r", pos + 2) || len if @next_cr < pos + 2
        content = normalize_cr(content) if @next_cr < @pos
        content = replace_nul(content) if @has_nul
        @can_merge_text = 0
        cmt = XML::Comment._fast_new(@doc, content, start_line)
        if @depth == 0
          @doc._append_child_fast(cmt)
        else
          parent._append_child_fast(cmt)
        end
        parent
      end

      def parse_doctype
        str = @str
        len = @len
        table = CHAR_CLASS

        skip_ws
        name_start = @pos
        while @pos < len && (table[str.getbyte(@pos)] & MASK_UNQUOTED_STOP) == 0
          @pos += 1
        end
        name = @pos > name_start ? str.byteslice(name_start, @pos - name_start) : nil

        skip_ws
        external_id = nil
        system_id   = nil

        if @pos + 6 <= len
          kw = str.byteslice(@pos, 6)
          if kw.casecmp?("PUBLIC")
            @pos += 6
            skip_ws
            external_id = scan_quoted_string
            skip_ws
            system_id = scan_quoted_string
          elsif kw.casecmp?("SYSTEM")
            @pos += 6
            skip_ws
            system_id = scan_quoted_string
          end
        end

        gt = str.byteindex(">", @pos)
        @pos = gt ? gt + 1 : len

        unless @has_doctype || @is_fragment || @depth > 0
          dtd = XML::DTD._fast_new(@doc, name, external_id, system_id)
          @doc._internal_subset = dtd
          @doc._append_child_fast(dtd)
          @has_doctype = true
        end
      end

      def parse_pi(parent, pos)
        str = @str
        len = @len
        start_line = @line
        # Per WHATWG HTML / libxml2 >= 2.14, '<?...' in HTML4 is a bogus comment up to '>' (or EOF)
        gt = str.byteindex(">", pos + 1)
        content = gt ? str.byteslice(pos + 1, gt - (pos + 1)) : str.byteslice(pos + 1, len - (pos + 1))
        @pos = gt ? gt + 1 : len
        @can_merge_text = 0
        cmt = XML::Comment._fast_new(@doc, content, start_line)
        if @depth == 0
          @doc._append_child_fast(cmt)
        else
          parent._append_child_fast(cmt)
        end
      end

      def normalize_cr(s)
        len = s.bytesize
        cr = s.byteindex("\r", 0)
        return s unless cr

        all_crlf = true
        p = cr
        while p
          if p + 1 >= len || s.getbyte(p + 1) != 10
            all_crlf = false
            break
          end
          p = s.byteindex("\r", p + 2)
        end
        if all_crlf
          s.delete!("\r")
          return s
        end

        s.gsub!("\r\n", "\n")
        s.tr!("\r", "\n")
        s
      end

      def scan_quoted_string
        return nil if @pos >= @len

        q = @str.getbyte(@pos)
        return nil unless q == 34 || q == 39

        @pos += 1
        start = @pos
        qend = @str.byteindex(q == 34 ? '"' : "'", start)
        unless qend
          val = @str.byteslice(start, @len - start)
          @pos = @len
          return val
        end
        val = @str.byteslice(start, qend - start)
        @pos = qend + 1
        val
      end

      def skip_ws
        str = @str
        len = @len
        pos = @pos
        table = CHAR_CLASS
        while pos < len
          b = str.getbyte(pos)
          break if (table[b] & MASK_WS) == 0
          if b == 10
            @line += 1
            @line_start = pos + 1
          end
          pos += 1
        end
        @pos = pos
      end

      def replace_nul(s)
        return s unless s.byteindex("\0")

        s.gsub("\0", "\uFFFD")
      end

      def lowercase_slice(start, nlen)
        s = @str.byteslice(start, nlen)
        # Fast check if any uppercase ASCII byte exists before calling downcase!
        i = 0
        while i < nlen
          b = s.getbyte(i)
          if b >= 65 && b <= 90
            s.downcase!(:ascii)
            break
          end
          i += 1
        end
        s = replace_nul(s) if @has_nul
        s
      end

      def intern_extra_tag(start, nlen)
        raw = lowercase_slice(start, nlen)
        pool = (@extra_tags ||= {})
        pool[raw] ||= -raw
      end

      def intern_extra_attr(start, nlen)
        raw = lowercase_slice(start, nlen)
        pool = (@extra_attrs ||= {})
        pool[raw] ||= -raw
      end
    end
  end

  module XML
    class Element
      # Single-shot shape-stable initializer matching XML::Node#_init_node ivar order exactly.
      def _init_elem_child(doc, name, attrs, line, parent, prev)
        @document     = doc
        @node_type    = Node::ELEMENT_NODE
        @name         = name
        @parent       = parent
        @first_child  = nil
        @last_child   = nil
        @prev_sibling = prev
        @next_sibling = nil
        @content      = nil
        @attrs        = attrs
        @namespace    = nil
        @ns_defs      = nil
        @line         = line
        self
      end

      # Monomorphic Element child creation + linking (inlines GC bump-pointer allocate!)
      def _link_elem_child(doc, name, attrs, line)
        last = @last_child
        elem = XML::Element.allocate
        elem._init_elem_child(doc, name, attrs, line, self, last)
        if last
          last._next_sibling = elem
          @last_child = elem
        else
          @first_child = elem
          @last_child = elem
        end
        elem
      end

      # Monomorphic Text child creation + linking (inlines GC bump-pointer allocate!)
      def _link_text_child(doc, content, line)
        last = @last_child
        txt = XML::Text.allocate
        txt._init_text_child(doc, content, line, self, last)
        if last
          last._next_sibling = txt
          @last_child = txt
        else
          @first_child = txt
          @last_child = txt
        end
        txt
      end
    end

    class Text
      # Single-shot shape-stable initializer matching XML::Node#_init_node ivar order exactly.
      def _init_text_child(doc, content, line, parent, prev)
        @document     = doc
        @node_type    = Node::TEXT_NODE
        @name         = "text"
        @parent       = parent
        @first_child  = nil
        @last_child   = nil
        @prev_sibling = prev
        @next_sibling = nil
        @content      = content
        @attrs        = nil
        @namespace    = nil
        @ns_defs      = nil
        @line         = line
        self
      end
    end
  end
end
