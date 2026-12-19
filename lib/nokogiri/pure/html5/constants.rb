# frozen_string_literal: true

module Nokogiri
  module Pure
    module Html5
      # Shared, immutable tables for the HTML5 parser and serializer.
      module Constants
        NS_HTML = 0
        NS_SVG = 1
        NS_MATHML = 2

        HTML_NS_URI = "http://www.w3.org/1999/xhtml".freeze
        SVG_NS_URI = "http://www.w3.org/2000/svg".freeze
        MATHML_NS_URI = "http://www.w3.org/1998/Math/MathML".freeze
        XLINK_NS_URI = "http://www.w3.org/1999/xlink".freeze
        XML_NS_URI = "http://www.w3.org/XML/1998/namespace".freeze
        XMLNS_NS_URI = "http://www.w3.org/2000/xmlns/".freeze

        NO_QUIRKS = 0
        QUIRKS = 1
        LIMITED_QUIRKS = 2

        TAG_UNKNOWN = 0
        TAG_A = 1
        TAG_NAMES = [
          "unknown",
          "a", "abbr", "acronym", "address", "altglyph", "altglyphdef", "altglyphitem", "animate",
          "animatecolor", "animatemotion", "animatetransform", "applet", "area", "article", "aside", "audio",
          "b", "base", "basefont", "bdi", "bdo", "bgsound", "big", "blink", "blockquote", "body", "br",
          "button", "canvas", "caption", "center", "circle", "cite", "clippath", "code", "col", "colgroup",
          "command", "content", "data", "datalist", "dd", "defs", "del", "desc", "details", "dfn", "dialog",
          "dir", "div", "dl", "dt", "ellipse", "element", "em", "embed", "feblend", "fecolormatrix",
          "fecomponenttransfer", "fecomposite", "feconvolvematrix", "fediffuselighting", "fedisplacementmap",
          "fedistantlight", "fedropshadow", "feflood", "fefunca", "fefuncb", "fefuncg", "fefuncr",
          "fegaussianblur", "feimage", "femerge", "femergenode", "femorphology", "feoffset", "fepointlight",
          "fespecularlighting", "fespotlight", "fetile", "feturbulence", "fieldset", "figcaption", "figure",
          "filter", "font", "footer", "foreignobject", "form", "frame", "frameset", "g", "glyph", "glyphref",
          "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup", "hr", "html", "i", "iframe",
          "image", "img", "input", "ins", "isindex", "kbd", "keygen", "label", "legend", "li", "line", "link",
          "lineargradient", "listing", "main", "malignmark", "map", "mark", "marker", "marquee", "mask", "menu",
          "menuitem", "meta", "meter", "math", "maction", "maligngroup", "menclose", "merror", "mfenced", "mfrac", "mglyph", "mi", "mlabeledtr",
          "mlongdiv", "mmultiscripts", "mn", "mo", "mover", "mpadded", "mphantom", "mprescripts", "mroot",
          "mrow", "ms", "mspace", "msqrt", "mstyle", "msub", "msubsup", "msup", "mtable", "mtd", "mtext",
          "mtr", "munder", "munderover", "multicol", "nav", "nextid", "nobr", "noembed", "noframes",
          "noscript", "object", "ol", "optgroup", "option", "output", "p", "param", "path", "pattern",
          "picture", "plaintext", "polygon", "polyline", "pre", "progress", "q", "rb", "rect", "rp", "rt",
          "rtc", "ruby", "s", "samp", "script", "search", "section", "select", "set", "slot", "small",
          "source", "spacer", "span", "stop", "strike", "strong", "style", "sub", "summary", "sup", "svg",
          "switch", "symbol", "table", "tbody", "td", "template", "text", "textpath", "textarea", "tfoot",
          "th", "thead", "time", "title", "tr", "track", "tspan", "tt", "u", "ul", "use", "var", "video",
          "view", "wbr", "xmp", "annotation", "annotation-xml",
        ].freeze

        index = 2
        while index < TAG_NAMES.length
          tag_name = TAG_NAMES[index]
          const_set("TAG_#{tag_name.upcase.tr('-', '_')}".to_sym, index)
          index += 1
        end

        TAG_ID_BY_NAME = begin
          ids = {}
          index = 1
          while index < TAG_NAMES.length
            ids[TAG_NAMES[index]] = index
            index += 1
          end
          ids.freeze
        end

        # Little-endian packing of up to seven lowercase ASCII bytes into an immediate Fixnum.
        TAG_ID_PACKED = begin
          ids = {}
          index = 1
          while index < TAG_NAMES.length
            name = TAG_NAMES[index]
            if name.bytesize <= 7
              packed = 0
              byte_index = 0
              while byte_index < name.bytesize
                packed |= name.getbyte(byte_index) << (byte_index * 8)
                byte_index += 1
              end
              ids[packed] = index
            end
            index += 1
          end
          ids.freeze
        end

        # Big-endian packing of up to seven lowercase ASCII bytes via Fixnum * 256 + byte
        # (avoids Integer#<< C calls under ZJIT).
        TAG_ID_PACKED_BE = begin
          ids = {}
          index = 1
          while index < TAG_NAMES.length
            name = TAG_NAMES[index]
            if name.bytesize <= 7
              packed = 0
              byte_index = 0
              while byte_index < name.bytesize
                packed = packed * 256 + name.getbyte(byte_index)
                byte_index += 1
              end
              ids[packed] = index
            end
            index += 1
          end
          ids.freeze
        end

        ATTR_NAME_PACKED = begin
          names = [
            "id", "class", "href", "src", "type", "name", "value", "style", "rel", "alt", "title", "width",
            "height", "lang", "charset", "content", "role", "target", "action", "method", "colspan", "rowspan",
            "for", "checked", "disabled", "selected", "dir", "hidden", "xmlns", "version", "viewbox", "d",
            "fill", "stroke", "cx", "cy", "r", "x", "y", "dx", "dy", "rx", "ry", "x1", "y1", "x2",
            "y2", "points", "data-id", "data-x", "data-y", "allow", "async", "autoplay", "cite", "cols",
            "coords", "default", "defer", "enctype", "form", "headers", "high", "ismap", "kind", "label",
            "list", "loop", "low", "max", "media", "min", "muted", "open", "optimum", "pattern", "poster",
            "preload", "rows", "sandbox", "scope", "shape", "size", "span", "srclang", "srcdoc", "srcset",
            "start", "step", "usemap", "wrap", "encoding", "xml", "aria", "role", "tabindex",
          ]
          packed_names = {}
          index = 0
          while index < names.length
            name = names[index]
            if name.bytesize <= 7
              packed = 0
              byte_index = 0
              while byte_index < name.bytesize
                packed |= name.getbyte(byte_index) << (byte_index * 8)
                byte_index += 1
              end
              packed_names[packed] = name.freeze
            end
            index += 1
          end
          packed_names.freeze
        end

        ATTR_NAME_PACKED_BE = begin
          packed_names = {}
          ATTR_NAME_PACKED.each_value do |name|
            packed = 0
            byte_index = 0
            while byte_index < name.bytesize
              packed = packed * 256 + name.getbyte(byte_index)
              byte_index += 1
            end
            packed_names[packed] = name
          end
          packed_names.freeze
        end

        FLAG_VOID = 1 << 0
        FLAG_SPECIAL = 1 << 1
        FLAG_FORMATTING = 1 << 2
        FLAG_SCOPE_BASE = 1 << 3
        FLAG_IMPLIED_END = 1 << 4
        FLAG_IMPLIED_END_THOROUGH = 1 << 5
        FLAG_HEADING = 1 << 6
        FLAG_RAWTEXT = 1 << 7
        FLAG_RCDATA = 1 << 8
        FLAG_FOSTER_TABLE = 1 << 9
        FLAG_PRE_NEWLINE = 1 << 10
        FLAG_IN_BODY_CLOSE_P = 1 << 11
        FLAG_FOREIGN_BREAKOUT = 1 << 12
        FLAG_MATHML_TEXT_INT = 1 << 13
        FLAG_SVG_HTML_INT = 1 << 14

        TAG_FLAGS = begin
          flags = Array.new(TAG_NAMES.length, 0)
          groups = [
            [FLAG_VOID, %w[area base basefont bgsound br col embed frame hr img input keygen link meta param source track wbr]],
            [FLAG_SPECIAL, %w[
              address applet area article aside base basefont bgsound blockquote body br button caption center col
              colgroup dd details dir div dl dt embed fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6
              head header hgroup hr html iframe img input keygen li link listing main marquee menu meta nav noembed noframes
              noscript object ol p param plaintext pre script search section select source style summary table tbody td template
              textarea tfoot th thead title tr track ul wbr xmp
            ]],
            [FLAG_FORMATTING, %w[a b big code em font i nobr s small strike strong tt u]],
            [FLAG_SCOPE_BASE, %w[applet caption html table td th marquee object template]],
            [FLAG_IMPLIED_END, %w[dd dt li optgroup option p rb rp rt rtc]],
            [FLAG_IMPLIED_END_THOROUGH, %w[dd dt li optgroup option p rb rp rt rtc caption colgroup tbody td tfoot th thead tr]],
            [FLAG_HEADING, %w[h1 h2 h3 h4 h5 h6]],
            [FLAG_RAWTEXT, %w[iframe noembed noframes style xmp]],
            [FLAG_RCDATA, %w[title textarea]],
            [FLAG_FOSTER_TABLE, %w[table tbody tfoot thead tr]],
            [FLAG_PRE_NEWLINE, %w[pre listing textarea]],
            [FLAG_IN_BODY_CLOSE_P, %w[
              address article aside blockquote center details dialog dir div dl fieldset figcaption figure footer header
              hgroup main menu nav ol p search section summary ul
            ]],
            [FLAG_FOREIGN_BREAKOUT, %w[
              b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr i img li listing menu
              meta nobr ol p pre ruby s small span strong strike sub sup table tt u ul var
            ]],
            [FLAG_MATHML_TEXT_INT, %w[mi mo mn ms mtext]],
            [FLAG_SVG_HTML_INT, %w[foreignobject desc title]],
          ]
          group_index = 0
          while group_index < groups.length
            flag = groups[group_index][0]
            names = groups[group_index][1]
            name_index = 0
            while name_index < names.length
              tag_id = TAG_ID_BY_NAME[names[name_index]]
              flags[tag_id] |= flag if tag_id
              name_index += 1
            end
            group_index += 1
          end
          flags.freeze
        end

        SVG_TAG_ADJUSTMENTS = {
          "altglyph" => "altGlyph",
          "altglyphdef" => "altGlyphDef",
          "altglyphitem" => "altGlyphItem",
          "animatecolor" => "animateColor",
          "animatemotion" => "animateMotion",
          "animatetransform" => "animateTransform",
          "clippath" => "clipPath",
          "feblend" => "feBlend",
          "fecolormatrix" => "feColorMatrix",
          "fecomponenttransfer" => "feComponentTransfer",
          "fecomposite" => "feComposite",
          "feconvolvematrix" => "feConvolveMatrix",
          "fediffuselighting" => "feDiffuseLighting",
          "fedisplacementmap" => "feDisplacementMap",
          "fedistantlight" => "feDistantLight",
          "fedropshadow" => "feDropShadow",
          "feflood" => "feFlood",
          "fefunca" => "feFuncA",
          "fefuncb" => "feFuncB",
          "fefuncg" => "feFuncG",
          "fefuncr" => "feFuncR",
          "fegaussianblur" => "feGaussianBlur",
          "feimage" => "feImage",
          "femerge" => "feMerge",
          "femergenode" => "feMergeNode",
          "femorphology" => "feMorphology",
          "feoffset" => "feOffset",
          "fepointlight" => "fePointLight",
          "fespecularlighting" => "feSpecularLighting",
          "fespotlight" => "feSpotLight",
          "fetile" => "feTile",
          "feturbulence" => "feTurbulence",
          "foreignobject" => "foreignObject",
          "glyphref" => "glyphRef",
          "lineargradient" => "linearGradient",
          "radialgradient" => "radialGradient",
          "textpath" => "textPath",
        }.freeze

        SVG_ATTR_ADJUSTMENTS = {
          "attributename" => "attributeName",
          "attributetype" => "attributeType",
          "basefrequency" => "baseFrequency",
          "baseprofile" => "baseProfile",
          "calcmode" => "calcMode",
          "clippathunits" => "clipPathUnits",
          "diffuseconstant" => "diffuseConstant",
          "edgemode" => "edgeMode",
          "filterunits" => "filterUnits",
          "glyphref" => "glyphRef",
          "gradienttransform" => "gradientTransform",
          "gradientunits" => "gradientUnits",
          "kernelmatrix" => "kernelMatrix",
          "kernelunitlength" => "kernelUnitLength",
          "keypoints" => "keyPoints",
          "keysplines" => "keySplines",
          "keytimes" => "keyTimes",
          "lengthadjust" => "lengthAdjust",
          "limitingconeangle" => "limitingConeAngle",
          "markerheight" => "markerHeight",
          "markerunits" => "markerUnits",
          "markerwidth" => "markerWidth",
          "maskcontentunits" => "maskContentUnits",
          "maskunits" => "maskUnits",
          "numoctaves" => "numOctaves",
          "pathlength" => "pathLength",
          "patterncontentunits" => "patternContentUnits",
          "patterntransform" => "patternTransform",
          "patternunits" => "patternUnits",
          "pointsatx" => "pointsAtX",
          "pointsaty" => "pointsAtY",
          "pointsatz" => "pointsAtZ",
          "preservealpha" => "preserveAlpha",
          "preserveaspectratio" => "preserveAspectRatio",
          "primitiveunits" => "primitiveUnits",
          "refx" => "refX",
          "refy" => "refY",
          "repeatcount" => "repeatCount",
          "repeatdur" => "repeatDur",
          "requiredextensions" => "requiredExtensions",
          "requiredfeatures" => "requiredFeatures",
          "specularconstant" => "specularConstant",
          "specularexponent" => "specularExponent",
          "spreadmethod" => "spreadMethod",
          "startoffset" => "startOffset",
          "stddeviation" => "stdDeviation",
          "stitchtiles" => "stitchTiles",
          "surfacescale" => "surfaceScale",
          "systemlanguage" => "systemLanguage",
          "tablevalues" => "tableValues",
          "targetx" => "targetX",
          "targety" => "targetY",
          "textlength" => "textLength",
          "viewbox" => "viewBox",
          "viewtarget" => "viewTarget",
          "xchannelselector" => "xChannelSelector",
          "ychannelselector" => "yChannelSelector",
          "zoomandpan" => "zoomAndPan",
        }.freeze

        MATHML_ATTR_ADJUSTMENTS = {
          "definitionurl" => "definitionURL",
        }.freeze

        FOREIGN_ATTR_ADJUSTMENTS = {
          "xlink:actuate" => [:xlink, "actuate", :xlink].freeze,
          "xlink:arcrole" => [:xlink, "arcrole", :xlink].freeze,
          "xlink:href" => [:xlink, "href", :xlink].freeze,
          "xlink:role" => [:xlink, "role", :xlink].freeze,
          "xlink:show" => [:xlink, "show", :xlink].freeze,
          "xlink:title" => [:xlink, "title", :xlink].freeze,
          "xlink:type" => [:xlink, "type", :xlink].freeze,
          "xml:lang" => [:xml, "lang", :xml].freeze,
          "xml:space" => [:xml, "space", :xml].freeze,
          "xmlns" => [nil, "xmlns", :xmlns].freeze,
          "xmlns:xlink" => [:xmlns, "xlink", :xmlns].freeze,
        }.freeze

        INDENT_STRINGS = Array.new(25) { |n| -("\n" + (" " * n)) }.freeze

        class << self
          def doctype_quirks_mode(name, public_id, system_id, force_quirks)
            return QUIRKS if force_quirks
            return QUIRKS unless name && ascii_equal?(name, "html")

            if public_id
              return QUIRKS if ascii_equal?(public_id, "-//W3O//DTD W3 HTML Strict 3.0//EN//")
              return QUIRKS if ascii_equal?(public_id, "-/W3C/DTD HTML 4.0 Transitional/EN")
              return QUIRKS if ascii_equal?(public_id, "HTML")
            end
            return QUIRKS if system_id && ascii_equal?(system_id, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")

            if public_id
              return QUIRKS if public_id_starts_with_quirks_prefix?(public_id)

              if system_id.nil? || system_id.empty?
                return QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD HTML 4.01 Frameset//")
                return QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD HTML 4.01 Transitional//")
              end

              return LIMITED_QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD XHTML 1.0 Frameset//")
              return LIMITED_QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD XHTML 1.0 Transitional//")

              unless system_id.nil? || system_id.empty?
                return LIMITED_QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD HTML 4.01 Frameset//")
                return LIMITED_QUIRKS if ascii_starts_with?(public_id, "-//W3C//DTD HTML 4.01 Transitional//")
              end
            end

            NO_QUIRKS
          end

          private

          def public_id_starts_with_quirks_prefix?(public_id)
            prefixes = QUIRKS_PUBLIC_ID_PREFIXES
            index = 0
            while index < prefixes.length
              return true if ascii_starts_with?(public_id, prefixes[index])
              index += 1
            end
            false
          end

          def ascii_equal?(left, right)
            return false unless left.bytesize == right.bytesize

            index = 0
            while index < left.bytesize
              byte = left.getbyte(index)
              byte += 32 if byte >= 65 && byte <= 90
              other = right.getbyte(index)
              other += 32 if other >= 65 && other <= 90
              return false unless byte == other
              index += 1
            end
            true
          end

          def ascii_starts_with?(value, prefix)
            return false if value.bytesize < prefix.bytesize

            index = 0
            while index < prefix.bytesize
              byte = value.getbyte(index)
              byte += 32 if byte >= 65 && byte <= 90
              other = prefix.getbyte(index)
              other += 32 if other >= 65 && other <= 90
              return false unless byte == other
              index += 1
            end
            true
          end
        end

        QUIRKS_PUBLIC_ID_PREFIXES = [
          "+//Silmaril//dtd html Pro v0r11 19970101//",
          "-//AS//DTD HTML 3.0 asWedit + extensions//",
          "-//AdvaSoft Ltd//DTD HTML 3.0 asWedit + extensions//",
          "-//IETF//DTD HTML 2.0 Level 1//",
          "-//IETF//DTD HTML 2.0 Level 2//",
          "-//IETF//DTD HTML 2.0 Strict Level 1//",
          "-//IETF//DTD HTML 2.0 Strict Level 2//",
          "-//IETF//DTD HTML 2.0 Strict//",
          "-//IETF//DTD HTML 2.0//",
          "-//IETF//DTD HTML 2.1E//",
          "-//IETF//DTD HTML 3.0//",
          "-//IETF//DTD HTML 3.2 Final//",
          "-//IETF//DTD HTML 3.2//",
          "-//IETF//DTD HTML 3//",
          "-//IETF//DTD HTML Level 0//",
          "-//IETF//DTD HTML Level 1//",
          "-//IETF//DTD HTML Level 2//",
          "-//IETF//DTD HTML Level 3//",
          "-//IETF//DTD HTML Strict Level 0//",
          "-//IETF//DTD HTML Strict Level 1//",
          "-//IETF//DTD HTML Strict Level 2//",
          "-//IETF//DTD HTML Strict Level 3//",
          "-//IETF//DTD HTML Strict//",
          "-//IETF//DTD HTML//",
          "-//IETF//DTD Strict HTML//",
          "-//Metrius//DTD Metrius Presentational//",
          "-//Microsoft//DTD Internet Explorer 2.0 HTML Strict//",
          "-//Microsoft//DTD Internet Explorer 2.0 HTML//",
          "-//Microsoft//DTD Internet Explorer 2.0 Tables//",
          "-//Microsoft//DTD Internet Explorer 3.0 HTML Strict//",
          "-//Microsoft//DTD Internet Explorer 3.0 HTML//",
          "-//Microsoft//DTD Internet Explorer 3.0 Tables//",
          "-//Netscape Comm. Corp.//DTD HTML//",
          "-//Netscape Comm. Corp.//DTD Strict HTML//",
          "-//O'Reilly and Associates//DTD HTML 2.0//",
          "-//O'Reilly and Associates//DTD HTML Extended 1.0//",
          "-//O'Reilly and Associates//DTD HTML Extended Relaxed 1.0//",
          "-//SQ//DTD HTML 2.0 HoTMetaL + extensions//",
          "-//SoftQuad Software//DTD HoTMetaL PRO 6.0::19990601::extensions to HTML 4.0//",
          "-//SoftQuad//DTD HoTMetaL PRO 4.0::19971010::extensions to HTML 4.0//",
          "-//Spyglass//DTD HTML 2.0 Extended//",
          "-//Sun Microsystems Corp.//DTD HotJava HTML//",
          "-//Sun Microsystems Corp.//DTD HotJava Strict HTML//",
          "-//W3C//DTD HTML 3 1995-03-24//",
          "-//W3C//DTD HTML 3.2 Draft//",
          "-//W3C//DTD HTML 3.2 Final//",
          "-//W3C//DTD HTML 3.2//",
          "-//W3C//DTD HTML 3.2S Draft//",
          "-//W3C//DTD HTML Experimental 19960712//",
          "-//W3C//DTD HTML Experimental 970421//",
          "-//W3C//DTD W3 HTML//",
          "-//W3O//DTD W3 HTML 3.0//",
          "-//WebTechs//DTD Mozilla HTML 2.0//",
          "-//WebTechs//DTD Mozilla HTML//",
        ].freeze
      end
    end
  end
end
