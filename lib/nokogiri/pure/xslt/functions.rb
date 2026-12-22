# frozen_string_literal: true

require "date"
require "time"
require "uri"
require_relative "exslt_date"

module Nokogiri
  module Pure
    module XSLT
      # W3C XSLT 1.0 functions, EXSLT libraries (common, functions, math, dates-and-times,
      # strings, sets, dynamic, saxon, libxslt), and Nokogiri::XSLT custom Ruby extension dispatch.
      module Functions
        EXSLT_DYNAMIC     = "http://exslt.org/dynamic".freeze
        SAXON_NS          = "http://icl.com/saxon".freeze
        LIBXSLT_NS        = "http://xmlsoft.org/XSLT/namespace".freeze
        XT_NS             = "http://www.jclark.com/xt".freeze
        XALAN_REDIRECT_NS = "org.apache.xalan.xslt.extensions.Redirect".freeze

        # External XPath object returned by saxon:expression() -> exsl:object-type() == "external"
        SaxonExpression = Struct.new(:ast, :ns_map)

        HEX_UPPER = "0123456789ABCDEF".freeze

        XSLT_BUILTIN_FUNCTIONS = {
          "current"             => true,
          "document"            => true,
          "key"                 => true,
          "generate-id"         => true,
          "system-property"     => true,
          "format-number"       => true,
          "unparsed-entity-uri" => true,
          "function-available"  => true,
          "element-available"   => true,
        }.freeze

        EXSLT_COMMON_FUNCS = { "node-set" => true, "object-type" => true }.freeze

        EXSLT_MATH_FUNCS = {
          "max" => true, "min" => true, "highest" => true, "lowest" => true,
          "abs" => true, "sqrt" => true, "power" => true, "constant" => true,
          "log" => true, "exp" => true, "sin" => true, "cos" => true, "tan" => true,
          "asin" => true, "acos" => true, "atan" => true, "atan2" => true, "random" => true,
        }.freeze

        EXSLT_DATE_FUNCS = {
          "date-time" => true, "date" => true, "time" => true, "year" => true,
          "month-in-year" => true, "day-in-month" => true, "day-of-week-in-month" => true,
          "day-in-week" => true, "day-in-year" => true, "week-in-year" => true,
          "week-in-month" => true, "hour-in-day" => true, "minute-in-hour" => true,
          "second-in-minute" => true, "leap-year" => true, "month-name" => true,
          "month-abbreviation" => true, "day-name" => true, "day-abbreviation" => true,
          "seconds" => true, "duration" => true, "difference" => true, "add" => true,
          "add-duration" => true, "sum" => true,
        }.freeze

        EXSLT_DYNAMIC_FUNCS = {
          "evaluate" => true, "map" => true,
        }.freeze

        SAXON_FUNCS = {
          "expression" => true, "eval" => true, "evaluate" => true,
          "line-number" => true, "node-set" => true,
        }.freeze

        LIBXSLT_FUNCS = {
          "node-set" => true,
        }.freeze

        XT_FUNCS = {
          "node-set" => true,
        }.freeze

        XSLT_ALL_ELEMENTS = {
          "apply-templates" => true, "apply-imports" => true, "call-template" => true,
          "for-each" => true, "value-of" => true, "copy-of" => true, "copy" => true,
          "if" => true, "choose" => true, "when" => true, "otherwise" => true,
          "variable" => true, "param" => true, "with-param" => true, "sort" => true,
          "element" => true, "attribute" => true, "text" => true, "comment" => true,
          "processing-instruction" => true, "number" => true, "message" => true,
          "fallback" => true, "decimal-format" => true, "document" => true,
        }.freeze

        EXSLT_STR_FUNCS = {
          "tokenize" => true, "split" => true, "concat" => true, "padding" => true,
          "align" => true, "replace" => true, "encode-uri" => true, "decode-uri" => true,
        }.freeze

        EXSLT_SET_FUNCS = {
          "difference" => true, "intersection" => true, "distinct" => true,
          "has-same-node" => true, "leading" => true, "trailing" => true,
        }.freeze

        MONTH_NAMES = [
          nil, "January", "February", "March", "April", "May", "June",
          "July", "August", "September", "October", "November", "December",
        ].freeze

        MONTH_ABBRS = [
          nil, "Jan", "Feb", "Mar", "Apr", "May", "Jun",
          "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ].freeze

        # EXSLT Sunday = 1 .. Saturday = 7
        DAY_NAMES = [
          nil, "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
        ].freeze

        DAY_ABBRS = [
          nil, "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
        ].freeze

        MATH_CONSTANTS = {
          "PI"      => "3.14159265358979323846264338327950288419716939937510",
          "E"       => "2.71828182845904523536028747135266249775724709369995",
          "SQRRT2"  => "1.41421356237309504880168872420969807856967187537694",
          "LN2"     => "0.69314718055994530941723212145817656807550013436025",
          "LN10"    => "2.30258509299404568401799145468436420760110148862877",
          "LOG2E"   => "1.44269504088896340735992468100189213742664595415298",
          "SQRT1_2" => "0.70710678118654752440084436210484903928483593768847",
        }.freeze

        class << self
          def dispatch(ev, proc_ctx, prefix, local, args, ctx_node, pos, size)
            argc = args.length

            if prefix.nil?
              return dispatch_xslt_core(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            end

            uri = ev.resolve_prefix_uri(prefix)
            exp = XSLT.expanded_name(uri, local)

            # 1. Stylesheet-defined EXSLT func:function
            if (func_def = proc_ctx.compiled.exslt_functions[exp])
              eval_args = Array.new(argc) { |i| ev.eval_expr(args[i], ctx_node, pos, size) }
              return proc_ctx.invoke_exslt_function(func_def, eval_args, ctx_node, pos, size)
            end

            # 2. Custom Ruby XSLT extension function registered via Nokogiri::XSLT.register / modules
            modules = Nokogiri::XSLT._modules
            if (handler_class = modules[uri])
              handler = proc_ctx.extension_handler_instance(uri, handler_class)
              sym = local.to_sym
              if handler_class.instance_methods(false).include?(sym) ||
                  (handler.respond_to?(sym) && !Object.instance_methods.include?(sym))
                doc = ctx_node.is_a?(XML::Node) ? (ctx_node.document || proc_ctx.source_doc) : proc_ctx.source_doc
                ruby_args = Array.new(argc)
                i = 0
                while i < argc
                  v = ev.eval_expr(args[i], ctx_node, pos, size)
                  ruby_args[i] = if v.is_a?(Array)
                    XML::NodeSet._from_array(doc, v)
                  elsif v.is_a?(ResultTreeFragment)
                    v.string_value
                  else
                    v
                  end
                  i += 1
                end

                # Invoke directly so Ruby exceptions (e.g. ArgumentError) unwind immediately!
                ret = handler.public_send(sym, *ruby_args)
                return ev.xslt_marshal_ruby_return(ret, doc)
              end
            end

            # 3. Built-in EXSLT & extension namespaces
            case uri
            when EXSLT_COMMON
              return dispatch_exslt_common(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            when EXSLT_MATH
              return dispatch_exslt_math(ev, local, args, argc, ctx_node, pos, size)
            when EXSLT_DATE
              return dispatch_exslt_date(ev, local, args, argc, ctx_node, pos, size)
            when EXSLT_STR
              return dispatch_exslt_str(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            when EXSLT_SET
              return dispatch_exslt_set(ev, local, args, argc, ctx_node, pos, size)
            when EXSLT_DYNAMIC
              return dispatch_exslt_dynamic(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            when SAXON_NS
              return dispatch_saxon(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            when LIBXSLT_NS, XT_NS
              if local == "node-set"
                return dispatch_exslt_common(ev, proc_ctx, "node-set", args, argc, ctx_node, pos, size)
              end
            end

            raise RuntimeError, "Unregistered function: #{prefix}:#{local}"
          end

          # --- W3C XSLT 1.0 Section 12 & 15 Built-in Functions ---

          def dispatch_xslt_core(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            case local
            when "current"
              ev.xslt_check_arity!(argc, 0, 0, "current")
              [proc_ctx.current_node]

            when "document"
              ev.xslt_check_arity!(argc, 1, 2, "document")
              obj = ev.eval_expr(args[0], ctx_node, pos, size)
              base_arg = (argc == 2) ? ev.eval_expr(args[1], ctx_node, pos, size) : nil
              if argc == 2 && !base_arg.is_a?(Array)
                raise RuntimeError, "document() second argument must be a node-set"
              end
              base_url = if base_arg && !base_arg.empty?
                base_arg[0].document&.url
              elsif !obj.is_a?(Array)
                proc_ctx.compiled.base_url
              else
                nil
              end
              proc_ctx.load_documents(obj, base_url, ev)

            when "key"
              ev.xslt_check_arity!(argc, 2, 2, "key")
              key_name = ev.eval_to_string(args[0], ctx_node, pos, size)
              key_val  = ev.eval_expr(args[1], ctx_node, pos, size)
              uri, loc = XSLT.resolve_qname(key_name, ev.current_ns_map)
              exp = XSLT.expanded_name(uri, loc)
              doc = ctx_node.is_a?(XML::Node) ? (ctx_node.document || proc_ctx.source_doc) : proc_ctx.source_doc
              proc_ctx.lookup_key(exp, key_val, doc)

            when "generate-id"
              ev.xslt_check_arity!(argc, 0, 1, "generate-id")
              node = if argc == 0
                ctx_node
              else
                v = ev.eval_expr(args[0], ctx_node, pos, size)
                raise RuntimeError, "generate-id() argument must be a node-set" unless v.is_a?(Array)
                v.empty? ? nil : v[0]
              end
              node ? proc_ctx.generate_id_for(node) : ""

            when "system-property"
              ev.xslt_check_arity!(argc, 1, 1, "system-property")
              qname = ev.eval_to_string(args[0], ctx_node, pos, size)
              uri, loc = XSLT.resolve_qname(qname, ev.current_ns_map)
              if uri == XSLT_NS
                case loc
                when "version"    then 1.0
                when "vendor"     then "Nokogiri Pure Ruby"
                when "vendor-url" then "https://nokogiri.org"
                else ""
                end
              else
                ""
              end

            when "format-number"
              ev.xslt_check_arity!(argc, 2, 3, "format-number")
              num = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              pattern = ev.eval_to_string(args[1], ctx_node, pos, size)
              df_name = if argc == 3
                qn = ev.eval_to_string(args[2], ctx_node, pos, size)
                u, l = XSLT.resolve_qname(qn, ev.current_ns_map)
                XSLT.expanded_name(u, l)
              else
                nil
              end
              df = proc_ctx.compiled.decimal_formats[df_name] || (df_name.nil? ? Compiler::DEFAULT_DECIMAL_FORMAT : nil)
              raise RuntimeError, "Unknown decimal-format '#{df_name}'" unless df
              format_number(num, pattern, df)

            when "unparsed-entity-uri"
              ev.xslt_check_arity!(argc, 1, 1, "unparsed-entity-uri")
              ename = ev.eval_to_string(args[0], ctx_node, pos, size)
              doc = ctx_node.is_a?(XML::Node) ? (ctx_node.document || proc_ctx.source_doc) : proc_ctx.source_doc
              ent = doc._entities&.[](ename)
              if ent && ent.entity_type == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
                sys_id = ent.system_id
                if sys_id && !sys_id.empty?
                  if sys_id !~ %r{\A(?:[A-Za-z][A-Za-z0-9+.-]*:|/)} && doc.url && !doc.url.empty?
                    base = doc.url.sub(%r{\Afile://}, "")
                    File.expand_path(sys_id, File.dirname(base))
                  else
                    sys_id
                  end
                else
                  ""
                end
              else
                ""
              end

            when "function-available"
              ev.xslt_check_arity!(argc, 1, 1, "function-available")
              qn = ev.eval_to_string(args[0], ctx_node, pos, size)
              function_available?(qn, ev.current_ns_map, proc_ctx)

            when "element-available"
              ev.xslt_check_arity!(argc, 1, 1, "element-available")
              qn = ev.eval_to_string(args[0], ctx_node, pos, size)
              element_available?(qn, ev.current_ns_map)

            else
              raise RuntimeError, "Unregistered function: #{local}"
            end
          end

          def function_available?(qname, ns_map, proc_ctx)
            q = qname.strip
            if (colon = q.byteindex(":"))
              pref = q.byteslice(0, colon)
              loc  = q.byteslice(colon + 1, q.bytesize - colon - 1)
              uri  = ns_map[pref]
              return false unless uri
              exp = XSLT.expanded_name(uri, loc)
              return true if proc_ctx.compiled.exslt_functions.key?(exp)
              if (klass = Nokogiri::XSLT._modules[uri])
                sym = loc.to_sym
                return true if klass.instance_methods(false).include?(sym) ||
                               (klass.public_method_defined?(sym) && !Object.public_method_defined?(sym))
              end
              case uri
              when EXSLT_COMMON  then EXSLT_COMMON_FUNCS.key?(loc)
              when EXSLT_MATH    then EXSLT_MATH_FUNCS.key?(loc)
              when EXSLT_DATE    then EXSLT_DATE_FUNCS.key?(loc)
              when EXSLT_STR     then EXSLT_STR_FUNCS.key?(loc)
              when EXSLT_SET     then EXSLT_SET_FUNCS.key?(loc)
              when EXSLT_DYNAMIC then EXSLT_DYNAMIC_FUNCS.key?(loc)
              when SAXON_NS      then SAXON_FUNCS.key?(loc)
              when LIBXSLT_NS    then LIBXSLT_FUNCS.key?(loc)
              when XT_NS         then XT_FUNCS.key?(loc)
              else false
              end
            else
              XPathParser::CORE_FUNCTIONS.key?(q) || XSLT_BUILTIN_FUNCTIONS.key?(q)
            end
          rescue RuntimeError
            false
          end

          def element_available?(qname, ns_map)
            q = qname.strip
            if (colon = q.byteindex(":"))
              pref = q.byteslice(0, colon)
              loc  = q.byteslice(colon + 1, q.bytesize - colon - 1)
              uri  = ns_map[pref]
            else
              loc  = q
              uri  = ns_map[nil]
            end
            return false unless uri
            if uri == XSLT_NS
              XSLT_ALL_ELEMENTS.key?(loc)
            elsif uri == EXSLT_FUNC
              loc == "result"
            elsif uri == EXSLT_COMMON
              loc == "document"
            elsif uri == XT_NS
              loc == "document"
            elsif uri == SAXON_NS
              loc == "output"
            elsif uri == XALAN_REDIRECT_NS
              loc == "write"
            elsif uri == LIBXSLT_NS
              loc == "debug"
            else
              false
            end
          rescue RuntimeError
            false
          end

          # --- format-number() (W3C XSLT 1.0 Section 12.3 / JDK 1.1 DecimalFormat) ---

          def format_number(num, pattern, df)
            raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{pattern}'" if pattern.nil? || pattern.empty?

            pos_pat, neg_pat = split_format_subpatterns(pattern, df.pattern_separator)
            pos = parse_format_subpattern(pos_pat, df, pattern)
            neg = neg_pat ? parse_format_subpattern(neg_pat, df, pattern) : nil

            return df.nan if num.nan?

            # Match libxslt numbers.c: `if (number < 0)` (so -0.0 is NOT negative!)
            is_neg = num < 0.0
            abs_num = num.abs

            if abs_num.infinite?
              if is_neg
                if neg
                  return "#{neg[:prefix]}#{df.infinity}#{neg[:suffix]}"
                else
                  return "#{df.minus_sign}#{pos[:prefix]}#{df.infinity}#{pos[:suffix]}"
                end
              else
                return "#{pos[:prefix]}#{df.infinity}#{pos[:suffix]}"
              end
            end

            active = (is_neg && neg) ? neg : pos
            prefix = if is_neg
              neg ? neg[:prefix] : "#{df.minus_sign}#{pos[:prefix]}"
            else
              pos[:prefix]
            end
            suffix = active[:suffix]

            scaled = abs_num * pos[:multiplier]
            # Use Rational for exact half-even rounding at max_frac digits
            max_frac = pos[:max_frac]
            min_frac = pos[:min_frac]
            min_int  = pos[:min_int]
            int_hash = pos[:int_hash]
            grp_size = pos[:group_size]

            # Match libxslt numbers.c: '.#' behaves like '.0', '.##' like '.0#'
            if min_int == 0 && int_hash == 0 && min_frac == 0 && max_frac > 0
              min_frac = 1
            end

            factor = 10**max_frac
            rat = scaled.rationalize(1e-15) * factor
            # Match libxslt numbers.c (`number += 0.5 / scale`): half away from zero
            rounded_int = rat.round(half: :up).to_i

            digits = rounded_int.to_s
            if max_frac > 0
              if digits.length <= max_frac
                digits = ("0" * (max_frac - digits.length + 1)) + digits
              end
              int_str  = digits[0, digits.length - max_frac]
              frac_str = digits[-max_frac, max_frac]
            else
              int_str  = digits
              frac_str = ""
            end

            # Adjust integer digits: if value is 0 and min_int == 0 and frac present, omit leading 0
            if int_str == "0" && min_int == 0
              int_str = ""
            elsif int_str.length < min_int
              int_str = ("0" * (min_int - int_str.length)) + int_str
            end

            # Trim trailing fractional zeros down to min_frac
            if frac_str.length > min_frac
              end_i = frac_str.length
              while end_i > min_frac && frac_str.getbyte(end_i - 1) == 48
                end_i -= 1
              end
              frac_str = frac_str[0, end_i]
            end

            # Match libxslt numbers.c: emit leading "0" when floor(number) == 0 and min_int + min_frac == 0
            int_str = "0" if int_str.empty? && (frac_str.empty? || (min_int == 0 && min_frac == 0))

            # Apply grouping separator
            if grp_size > 0 && int_str.length > grp_size
              grouped = +""
              rem = int_str.length % grp_size
              idx = 0
              if rem > 0
                grouped << int_str[0, rem]
                idx = rem
              end
              while idx < int_str.length
                grouped << df.grouping_separator unless grouped.empty?
                grouped << int_str[idx, grp_size]
                idx += grp_size
              end
              int_str = grouped
            end

            # Map ASCII digits if zero_digit is non-ASCII
            if df.zero_digit != "0"
              base_cp = df.zero_digit.ord
              int_str  = map_zero_digits(int_str, base_cp)
              frac_str = map_zero_digits(frac_str, base_cp)
            end

            body = if !frac_str.empty?
              "#{int_str}#{df.decimal_separator}#{frac_str}"
            elsif max_frac == 0 && pos[:seen_dec]
              "#{int_str}#{df.decimal_separator}"
            else
              int_str
            end

            "#{prefix}#{body}#{suffix}"
          end

          def split_format_subpatterns(pattern, sep)
            parts = []
            buf = +""
            in_quote = false
            chars = pattern.chars
            i = 0
            len = chars.length
            while i < len
              ch = chars[i]
              if ch == "'"
                if in_quote && i + 1 < len && chars[i + 1] == "'"
                  buf << "''"
                  i += 2
                  next
                else
                  in_quote = !in_quote
                  buf << ch
                end
              elsif !in_quote && ch == sep
                parts << buf
                buf = +""
              else
                buf << ch
              end
              i += 1
            end
            parts << buf
            if parts.length > 2 || parts[0].empty? || (parts.length == 2 && parts[1].empty?)
              raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{pattern}'"
            end
            [parts[0], parts[1]]
          end

          def parse_format_subpattern(sub, df, full_pattern)
            zero  = df.zero_digit
            dig   = df.digit
            dec   = df.decimal_separator
            grp   = df.grouping_separator
            pct   = df.percent
            pmil  = df.per_mille

            chars = sub.chars
            len = chars.length
            i = 0

            # Scan prefix (everything before first active picture char: zero, dig, dec, grp)
            prefix = +""
            in_quote = false
            multiplier = 1
            seen_mult = false

            while i < len
              ch = chars[i]
              if ch == "'"
                if in_quote && i + 1 < len && chars[i + 1] == "'"
                  prefix << "'"
                  i += 2
                  next
                else
                  in_quote = !in_quote
                  i += 1
                  next
                end
              end
              if !in_quote && (ch == zero || ch == dig || ch == dec || ch == grp)
                break
              end
              if !in_quote && (ch == pct || ch == pmil)
                raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'" if seen_mult
                seen_mult = true
                multiplier = (ch == pct) ? 100 : 1000
              end
              prefix << ch
              i += 1
            end

            # Scan numeric picture
            seen_dec = false
            seen_zero_in_int = false
            seen_hash_in_frac = false
            has_digit_slot = false
            min_int = 0
            int_hash = 0
            min_frac = 0
            max_frac = 0
            group_size = 0
            int_slots_since_grp = 0
            last_was_grp = false

            while i < len
              ch = chars[i]
              if ch == "'"
                break
              elsif ch == dec
                if seen_dec || last_was_grp
                  raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
                end
                seen_dec = true
                group_size = int_slots_since_grp if group_size > 0
              elsif ch == grp
                if seen_dec || last_was_grp
                  raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
                end
                group_size = 1 # mark grouping active; updated after remaining int digits
                int_slots_since_grp = 0
                last_was_grp = true
              elsif ch == zero
                has_digit_slot = true
                last_was_grp = false
                if seen_dec
                  if seen_hash_in_frac
                    raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
                  end
                  min_frac += 1
                  max_frac += 1
                else
                  seen_zero_in_int = true
                  min_int += 1
                  int_slots_since_grp += 1
                end
              elsif ch == dig
                has_digit_slot = true
                last_was_grp = false
                if seen_dec
                  seen_hash_in_frac = true
                  max_frac += 1
                else
                  if seen_zero_in_int
                    raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
                  end
                  int_hash += 1
                  int_slots_since_grp += 1
                end
              else
                break
              end
              i += 1
            end

            if (!has_digit_slot && !seen_dec) || last_was_grp
              raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
            end
            group_size = int_slots_since_grp if group_size > 0 && !seen_dec

            # Scan suffix (must NOT contain active picture chars outside quotes!)
            suffix = +""
            in_quote = false
            while i < len
              ch = chars[i]
              if ch == "'"
                if in_quote && i + 1 < len && chars[i + 1] == "'"
                  suffix << "'"
                  i += 2
                  next
                else
                  in_quote = !in_quote
                  i += 1
                  next
                end
              end
              if !in_quote
                if ch == zero || ch == dig || ch == dec || ch == grp
                  raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'"
                end
                if ch == pct || ch == pmil
                  raise RuntimeError, "xsltFormatNumberConversion : error in format string '#{full_pattern}'" if seen_mult
                  seen_mult = true
                  multiplier = (ch == pct) ? 100 : 1000
                end
              end
              suffix << ch
              i += 1
            end

            {
              prefix: prefix,
              suffix: suffix,
              multiplier: multiplier,
              min_int: min_int,
              int_hash: int_hash,
              min_frac: min_frac,
              max_frac: max_frac,
              group_size: group_size,
              seen_dec: seen_dec,
            }
          end

          def map_zero_digits(str, base_cp)
            out = +""
            str.each_char do |ch|
              cp = ch.ord
              if cp >= 48 && cp <= 57
                out << (base_cp + (cp - 48)).chr(Encoding::UTF_8)
              else
                out << ch
              end
            end
            out
          end

          # --- EXSLT Common (http://exslt.org/common) ---

          def dispatch_exslt_common(ev, _proc_ctx, local, args, argc, ctx_node, pos, size)
            case local
            when "node-set"
              ev.xslt_check_arity!(argc, 1, 1, "exsl:node-set")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              if v.is_a?(ResultTreeFragment)
                [v.doc]
              elsif v.is_a?(Array)
                v
              else
                d = XML::Document.new
                s = ev.to_string(v)
                d._append_child_fast(XML::Text._fast_new(d, s, 0)) unless s.empty?
                [d]
              end

            when "object-type"
              ev.xslt_check_arity!(argc, 1, 1, "exsl:object-type")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              if v.is_a?(String)
                "string"
              elsif v.is_a?(Float) || v.is_a?(Integer)
                "number"
              elsif v.equal?(true) || v.equal?(false)
                "boolean"
              elsif v.is_a?(Array)
                "node-set"
              elsif v.is_a?(ResultTreeFragment)
                "RTF"
              else
                "external"
              end

            else
              raise RuntimeError, "Unregistered function: exsl:#{local}"
            end
          end

          # --- EXSLT Math (http://exslt.org/math) ---

          def dispatch_exslt_math(ev, local, args, argc, ctx_node, pos, size)
            case local
            when "max"
              ev.xslt_check_arity!(argc, 1, 1, "math:max")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              return Float::NAN unless v.is_a?(Array) && !v.empty?
              best = -Float::INFINITY
              i = 0
              len = v.length
              while i < len
                n = ev.string_to_number(ev.node_string_value(v[i]))
                return Float::NAN if n.nan?
                best = n if n > best
                i += 1
              end
              best

            when "min"
              ev.xslt_check_arity!(argc, 1, 1, "math:min")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              return Float::NAN unless v.is_a?(Array) && !v.empty?
              best = Float::INFINITY
              i = 0
              len = v.length
              while i < len
                n = ev.string_to_number(ev.node_string_value(v[i]))
                return Float::NAN if n.nan?
                best = n if n < best
                i += 1
              end
              best

            when "highest"
              ev.xslt_check_arity!(argc, 1, 1, "math:highest")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              return [] unless v.is_a?(Array) && !v.empty?
              best = -Float::INFINITY
              res = []
              v.each do |node|
                n = ev.string_to_number(ev.node_string_value(node))
                return [] if n.nan?
                if n > best
                  best = n
                  res = [node]
                elsif n == best
                  res << node
                end
              end
              res

            when "lowest"
              ev.xslt_check_arity!(argc, 1, 1, "math:lowest")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              return [] unless v.is_a?(Array) && !v.empty?
              best = Float::INFINITY
              res = []
              v.each do |node|
                n = ev.string_to_number(ev.node_string_value(node))
                return [] if n.nan?
                if n < best
                  best = n
                  res = [node]
                elsif n == best
                  res << node
                end
              end
              res

            when "abs"
              ev.xslt_check_arity!(argc, 1, 1, "math:abs")
              ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size)).abs

            when "sqrt"
              ev.xslt_check_arity!(argc, 1, 1, "math:sqrt")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              (n.nan? || n < 0.0) ? Float::NAN : Math.sqrt(n)

            when "power"
              ev.xslt_check_arity!(argc, 2, 2, "math:power")
              a = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              b = ev.to_number(ev.eval_expr(args[1], ctx_node, pos, size))
              (a.nan? || b.nan?) ? Float::NAN : (a**b).to_f

            when "constant"
              ev.xslt_check_arity!(argc, 2, 2, "math:constant")
              name = ev.eval_to_string(args[0], ctx_node, pos, size)
              prec = ev.to_number(ev.eval_expr(args[1], ctx_node, pos, size)).to_i
              c = MATH_CONSTANTS[name]
              c ? c[0, [prec + 2, 1].max].to_f : Float::NAN

            when "log"
              ev.xslt_check_arity!(argc, 1, 1, "math:log")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              (n.nan? || n < 0.0) ? Float::NAN : Math.log(n)

            when "exp"
              ev.xslt_check_arity!(argc, 1, 1, "math:exp")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              n.nan? ? Float::NAN : Math.exp(n)

            when "sin"
              ev.xslt_check_arity!(argc, 1, 1, "math:sin")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              n.nan? ? Float::NAN : Math.sin(n)

            when "cos"
              ev.xslt_check_arity!(argc, 1, 1, "math:cos")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              n.nan? ? Float::NAN : Math.cos(n)

            when "tan"
              ev.xslt_check_arity!(argc, 1, 1, "math:tan")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              n.nan? ? Float::NAN : Math.tan(n)

            when "asin"
              ev.xslt_check_arity!(argc, 1, 1, "math:asin")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              (n.nan? || n < -1.0 || n > 1.0) ? Float::NAN : Math.asin(n)

            when "acos"
              ev.xslt_check_arity!(argc, 1, 1, "math:acos")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              (n.nan? || n < -1.0 || n > 1.0) ? Float::NAN : Math.acos(n)

            when "atan"
              ev.xslt_check_arity!(argc, 1, 1, "math:atan")
              n = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              n.nan? ? Float::NAN : Math.atan(n)

            when "atan2"
              ev.xslt_check_arity!(argc, 2, 2, "math:atan2")
              y = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              x = ev.to_number(ev.eval_expr(args[1], ctx_node, pos, size))
              (y.nan? || x.nan?) ? Float::NAN : Math.atan2(y, x)

            when "random"
              ev.xslt_check_arity!(argc, 0, 0, "math:random")
              rand

            else
              raise RuntimeError, "Unregistered function: math:#{local}"
            end
          end

          # --- EXSLT Dates and Times (http://exslt.org/dates-and-times) ---

          def dispatch_exslt_date(ev, local, args, argc, ctx_node, pos, size)
            case local
            when "date-time"
              ev.xslt_check_arity!(argc, 0, 0, "date:date-time")
              ExsltDate.fn_date_time

            when "date"
              ev.xslt_check_arity!(argc, 0, 1, "date:date")
              ExsltDate.fn_date(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "time"
              ev.xslt_check_arity!(argc, 0, 1, "date:time")
              ExsltDate.fn_time(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "year"
              ev.xslt_check_arity!(argc, 0, 1, "date:year")
              ExsltDate.fn_year(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "month-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-in-year")
              ExsltDate.fn_month_in_year(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-in-month"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-month")
              ExsltDate.fn_day_in_month(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-in-week"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-week")
              ExsltDate.fn_day_in_week(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-of-week-in-month"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-of-week-in-month")
              ExsltDate.fn_day_of_week_in_month(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-year")
              ExsltDate.fn_day_in_year(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "week-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:week-in-year")
              ExsltDate.fn_week_in_year(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "week-in-month"
              ev.xslt_check_arity!(argc, 0, 1, "date:week-in-month")
              ExsltDate.fn_week_in_month(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "hour-in-day"
              ev.xslt_check_arity!(argc, 0, 1, "date:hour-in-day")
              ExsltDate.fn_hour_in_day(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "minute-in-hour"
              ev.xslt_check_arity!(argc, 0, 1, "date:minute-in-hour")
              ExsltDate.fn_minute_in_hour(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "second-in-minute"
              ev.xslt_check_arity!(argc, 0, 1, "date:second-in-minute")
              ExsltDate.fn_second_in_minute(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "leap-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:leap-year")
              ExsltDate.fn_leap_year(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "month-name"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-name")
              ExsltDate.fn_month_name(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "month-abbreviation"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-abbreviation")
              ExsltDate.fn_month_abbreviation(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-name"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-name")
              ExsltDate.fn_day_name(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "day-abbreviation"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-abbreviation")
              ExsltDate.fn_day_abbreviation(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "seconds"
              ev.xslt_check_arity!(argc, 0, 1, "date:seconds")
              ExsltDate.fn_seconds(argc == 0 ? nil : ev.eval_to_string(args[0], ctx_node, pos, size))

            when "duration"
              ev.xslt_check_arity!(argc, 0, 1, "date:duration")
              if argc == 0
                ExsltDate.fn_duration(nil)
              else
                s = ev.eval_to_string(args[0], ctx_node, pos, size)
                ExsltDate.fn_duration(ev.string_to_number(s))
              end

            when "difference"
              ev.xslt_check_arity!(argc, 2, 2, "date:difference")
              ExsltDate.fn_difference(
                ev.eval_to_string(args[0], ctx_node, pos, size),
                ev.eval_to_string(args[1], ctx_node, pos, size)
              )

            when "add"
              ev.xslt_check_arity!(argc, 2, 2, "date:add")
              ExsltDate.fn_add(
                ev.eval_to_string(args[0], ctx_node, pos, size),
                ev.eval_to_string(args[1], ctx_node, pos, size)
              )

            when "add-duration"
              ev.xslt_check_arity!(argc, 2, 2, "date:add-duration")
              ExsltDate.fn_add_duration(
                ev.eval_to_string(args[0], ctx_node, pos, size),
                ev.eval_to_string(args[1], ctx_node, pos, size)
              )

            when "sum"
              ev.xslt_check_arity!(argc, 1, 1, "date:sum")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              raise RuntimeError, "date:sum() argument must be a node-set" unless v.is_a?(Array)
              ExsltDate.fn_sum(v, ev)

            else
              raise RuntimeError, "Unregistered function: date:#{local}"
            end
          end

          # --- EXSLT Dynamic (http://exslt.org/dynamic) ---

          def dispatch_exslt_dynamic(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            case local
            when "evaluate"
              ev.xslt_check_arity!(argc, 1, 1, "dyn:evaluate")
              expr_str = ev.eval_to_string(args[0], ctx_node, pos, size)
              return [] if expr_str.empty?
              proc_ctx.with_eval_depth do
                begin
                  ast = Compiler.sanitize_xpath_ast(XPathParser.parse(expr_str))
                  ev.eval_expr(ast, ctx_node, pos, size)
                rescue XML::XPath::SyntaxError
                  []
                end
              end

            when "map"
              ev.xslt_check_arity!(argc, 2, 2, "dyn:map")
              nodes = ev.eval_expr(args[0], ctx_node, pos, size)
              raise RuntimeError, "dyn:map() first argument must be a node-set" unless nodes.is_a?(Array)
              expr_str = ev.eval_to_string(args[1], ctx_node, pos, size)
              return [] if expr_str.empty? || nodes.empty?

              ast = begin
                Compiler.sanitize_xpath_ast(XPathParser.parse(expr_str))
              rescue XML::XPath::SyntaxError
                return []
              end

              proc_ctx.with_eval_depth do
                sorted = nodes.length > 1 ? ev.sort_doc_order!(nodes.dup) : nodes
                doc = XML::Document.new
                out = []
                seen = {}.compare_by_identity
                len = sorted.length
                i = 0
                while i < len
                  sub = begin
                    ev.eval_expr(ast, sorted[i], i + 1, len)
                  rescue XML::XPath::SyntaxError
                    nil
                  end
                  if sub.is_a?(Array)
                    j = 0
                    slen = sub.length
                    while j < slen
                      n = sub[j]
                      unless seen[n]
                        seen[n] = true
                        out << n
                      end
                      j += 1
                    end
                  elsif sub.equal?(true) || sub.equal?(false)
                    el = make_exsl_wrapper_elem(doc, "boolean", sub ? "true" : "")
                    out << el
                  elsif sub.is_a?(Float) || sub.is_a?(Integer)
                    el = make_exsl_wrapper_elem(doc, "number", ev.to_string(sub))
                    out << el
                  elsif sub.is_a?(String)
                    el = make_exsl_wrapper_elem(doc, "string", sub)
                    out << el
                  end
                  i += 1
                end
                out
              end

            else
              raise RuntimeError, "Unregistered function: dyn:#{local}"
            end
          end

          def make_exsl_wrapper_elem(doc, local_name, text)
            el = XML::Element._fast_new(doc, local_name, 0)
            ns = XML::Namespace.new(doc, "exsl", EXSLT_COMMON)
            el._ns_defs = [ns]
            el._namespace = ns
            el._append_child_fast(XML::Text._fast_new(doc, text, 0)) unless text.empty?
            doc._append_child_fast(el)
            el
          end

          # --- Saxon Extensions (http://icl.com/saxon) ---

          def dispatch_saxon(ev, proc_ctx, local, args, argc, ctx_node, pos, size)
            case local
            when "expression"
              ev.xslt_check_arity!(argc, 1, 1, "saxon:expression")
              expr_str = ev.eval_to_string(args[0], ctx_node, pos, size)
              ast = begin
                Compiler.sanitize_xpath_ast(XPathParser.parse(expr_str))
              rescue XML::XPath::SyntaxError => e
                raise RuntimeError, "saxon:expression: #{e.message}"
              end
              SaxonExpression.new(ast, ev.current_ns_map.dup)

            when "eval"
              ev.xslt_check_arity!(argc, 1, 1, "saxon:eval")
              obj = ev.eval_expr(args[0], ctx_node, pos, size)
              unless obj.is_a?(SaxonExpression)
                raise RuntimeError, "saxon:eval() argument must be a saxon:expression object"
              end
              proc_ctx.with_eval_depth do
                ev.eval_in_xslt(obj.ast, ctx_node, pos, size, obj.ns_map)
              end

            when "evaluate"
              ev.xslt_check_arity!(argc, 1, 1, "saxon:evaluate")
              expr_str = ev.eval_to_string(args[0], ctx_node, pos, size)
              ast = begin
                Compiler.sanitize_xpath_ast(XPathParser.parse(expr_str))
              rescue XML::XPath::SyntaxError => e
                raise RuntimeError, "saxon:evaluate: #{e.message}"
              end
              proc_ctx.with_eval_depth do
                ev.eval_expr(ast, ctx_node, pos, size)
              end

            when "line-number"
              ev.xslt_check_arity!(argc, 0, 1, "saxon:line-number")
              node = if argc == 0
                ctx_node
              else
                v = ev.eval_expr(args[0], ctx_node, pos, size)
                raise RuntimeError, "saxon:line-number() argument must be a node-set" unless v.is_a?(Array)
                v.empty? ? nil : v[0]
              end
              if node.is_a?(XML::Namespace)
                node = node.instance_variable_get(:@_xpath_parent)
              end
              if node && node.respond_to?(:line) && (ln = node.line) && ln > 0
                ln.to_f
              else
                -1.0
              end

            when "node-set"
              dispatch_exslt_common(ev, proc_ctx, "node-set", args, argc, ctx_node, pos, size)

            else
              raise RuntimeError, "Unregistered function: saxon:#{local}"
            end
          end

          # --- EXSLT Strings (http://exslt.org/strings) ---

          def dispatch_exslt_str(ev, _proc_ctx, local, args, argc, ctx_node, pos, size)
            case local
            when "tokenize"
              ev.xslt_check_arity!(argc, 1, 2, "str:tokenize")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              delims = (argc == 2) ? ev.eval_to_string(args[1], ctx_node, pos, size) : "\t\n\r "
              doc = XML::Document.new
              tokens = if delims.empty?
                str.chars
              else
                str.split(/[#{Regexp.escape(delims)}]+/).reject(&:empty?)
              end
              tokens.map do |tok|
                el = XML::Element._fast_new(doc, "token", 0)
                el._append_child_fast(XML::Text._fast_new(doc, tok, 0))
                doc._append_child_fast(el)
                el
              end

            when "split"
              ev.xslt_check_arity!(argc, 1, 2, "str:split")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              pat = (argc == 2) ? ev.eval_to_string(args[1], ctx_node, pos, size) : " "
              doc = XML::Document.new
              parts = if pat.empty?
                str.chars
              else
                # Match libexslt/strings.c: case-insensitive delimiter match, discard empty tokens
                res = []
                low_str = str.downcase
                low_pat = pat.downcase
                plen = low_pat.length
                pos_i = 0
                slen = str.length
                while pos_i < slen
                  idx = low_str.index(low_pat, pos_i)
                  if idx
                    res << str[pos_i, idx - pos_i] if idx > pos_i
                    pos_i = idx + plen
                  else
                    res << str[pos_i, slen - pos_i]
                    break
                  end
                end
                res
              end
              parts.map do |tok|
                el = XML::Element._fast_new(doc, "token", 0)
                el._append_child_fast(XML::Text._fast_new(doc, tok, 0))
                doc._append_child_fast(el)
                el
              end

            when "concat"
              ev.xslt_check_arity!(argc, 1, 1, "str:concat")
              v = ev.eval_expr(args[0], ctx_node, pos, size)
              return "" unless v.is_a?(Array)
              buf = +""
              v.each { |n| buf << ev.node_string_value(n) }
              buf

            when "padding"
              ev.xslt_check_arity!(argc, 1, 2, "str:padding")
              len = ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              return "" if len.nan? || len <= 0
              n = len.to_i
              chars = (argc == 2) ? ev.eval_to_string(args[1], ctx_node, pos, size) : " "
              return "" if chars.empty?
              ((chars * ((n / chars.length) + 1))[0, n]) || ""

            when "align"
              ev.xslt_check_arity!(argc, 2, 3, "str:align")
              target = ev.eval_to_string(args[0], ctx_node, pos, size)
              pad    = ev.eval_to_string(args[1], ctx_node, pos, size)
              align  = (argc == 3) ? ev.eval_to_string(args[2], ctx_node, pos, size) : "left"
              tlen = target.length
              plen = pad.length
              return target[0, plen] if tlen >= plen
              case align
              when "right"
                pad[0, plen - tlen] + target
              when "center"
                left = (plen - tlen) / 2
                pad[0, left] + target + pad[left + tlen, plen - left - tlen]
              else # left
                target + pad[tlen, plen - tlen]
              end

            when "replace"
              ev.xslt_check_arity!(argc, 3, 3, "str:replace")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              search_arg = ev.eval_expr(args[1], ctx_node, pos, size)
              repl_arg   = ev.eval_expr(args[2], ctx_node, pos, size)
              exslt_str_replace(ev, str, search_arg, repl_arg)

            when "encode-uri"
              ev.xslt_check_arity!(argc, 2, 3, "str:encode-uri")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              escape_reserved = ev.to_boolean(ev.eval_expr(args[1], ctx_node, pos, size))
              if argc == 3
                enc = ev.eval_to_string(args[2], ctx_node, pos, size)
                return "" unless enc.casecmp?("UTF-8")
              end
              exslt_encode_uri(str, escape_reserved)

            when "decode-uri"
              ev.xslt_check_arity!(argc, 1, 2, "str:decode-uri")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              if argc == 2
                enc = ev.eval_to_string(args[1], ctx_node, pos, size)
                return "" unless enc.casecmp?("UTF-8")
              end
              exslt_decode_uri(str)

            else
              raise RuntimeError, "Unregistered function: str:#{local}"
            end
          end

          def exslt_str_return_nodeset(str)
            doc = XML::Document.new
            txt = XML::Text._fast_new(doc, str, 0)
            doc._append_child_fast(txt)
            [txt]
          end

          def exslt_str_replace(ev, str, search_arg, repl_arg)
            searches = if search_arg.is_a?(Array)
              search_arg.map { |n| ev.node_string_value(n) }
            else
              [ev.to_string(search_arg)]
            end
            return exslt_str_return_nodeset(str) if searches.empty?

            n = searches.length
            repls = if repl_arg.is_a?(Array)
              Array.new(n) { |i| i < repl_arg.length ? ev.node_string_value(repl_arg[i]) : "" }
            else
              r0 = ev.to_string(repl_arg)
              Array.new(n) { |i| i == 0 ? r0 : "" }
            end

            # Find first empty search with non-empty replacement
            i_empty = -1
            i = 0
            while i < n
              if searches[i].empty? && !repls[i].empty?
                i_empty = i
                break
              end
              i += 1
            end

            buf = +""
            # Match by byte offsets on UTF-8 string
            slen = str.bytesize
            pos = 0
            seg = 0
            while pos < slen
              max_len = 0
              i_match = 0
              b = str.getbyte(pos)
              i = 0
              while i < n
                si = searches[i]
                sb = si.bytesize
                if sb > max_len && si.getbyte(0) == b && str.byteslice(pos, sb) == si
                  i_match = i
                  max_len = sb
                end
                i += 1
              end

              if max_len == 0
                if i_empty >= 0 && seg < pos
                  buf << str.byteslice(seg, pos - seg)
                  buf << repls[i_empty]
                  seg = pos
                end
                # Advance 1 UTF-8 char
                step = if b < 0x80
                  1
                elsif (b & 0xE0) == 0xC0
                  2
                elsif (b & 0xF0) == 0xE0
                  3
                else
                  4
                end
                pos += step
              else
                buf << str.byteslice(seg, pos - seg) if seg < pos
                r = repls[i_match]
                buf << r unless r.empty?
                pos += max_len
                seg = pos
              end
            end
            buf << str.byteslice(seg, pos - seg) if seg < pos
            exslt_str_return_nodeset(buf)
          end

          def exslt_encode_uri(str, escape_reserved)
            buf = +""
            i = 0
            len = str.bytesize
            while i < len
              b = str.getbyte(i)
              keep = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) ||
                     b == 64 || # libxml2 xmlURIEscapeStr never escapes '@'
                     b == 45 || b == 95 || b == 46 || b == 33 || b == 126 || b == 42 ||
                     b == 39 || b == 40 || b == 41 # - _ . ! ~ * ' ( )
              if !keep && !escape_reserved
                keep = b == 59 || b == 47 || b == 63 || b == 58 || b == 64 || b == 38 ||
                       b == 61 || b == 43 || b == 36 || b == 44 || b == 91 || b == 93 # ; / ? : @ & = + $ , [ ]
              end
              if keep
                buf << b.chr
              else
                buf << "%"
                buf << HEX_UPPER.getbyte((b >> 4) & 0x0F).chr
                buf << HEX_UPPER.getbyte(b & 0x0F).chr
              end
              i += 1
            end
            buf
          end

          def exslt_decode_uri(str)
            out = "".b
            i = 0
            len = str.bytesize
            while i < len
              b = str.getbyte(i)
              if b == 37 && i + 2 < len
                h1 = hex_val(str.getbyte(i + 1))
                h2 = hex_val(str.getbyte(i + 2))
                if h1 >= 0 && h2 >= 0
                  out << ((h1 << 4) | h2).chr
                  i += 3
                  next
                end
              end
              out << b.chr
              i += 1
            end
            out.force_encoding(Encoding::UTF_8)
            out.valid_encoding? ? out : ""
          end

          def hex_val(b)
            if b >= 48 && b <= 57
              b - 48
            elsif b >= 65 && b <= 70
              b - 55
            elsif b >= 97 && b <= 102
              b - 87
            else
              -1
            end
          end

          # --- EXSLT Sets (http://exslt.org/sets) ---

          def dispatch_exslt_set(ev, local, args, argc, ctx_node, pos, size)
            case local
            when "difference"
              ev.xslt_check_arity!(argc, 2, 2, "set:difference")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              b = ev.eval_expr(args[1], ctx_node, pos, size)
              return [] unless a.is_a?(Array) && b.is_a?(Array)
              bset = {}.compare_by_identity
              b.each { |n| bset[n] = true }
              a.reject { |n| bset[n] }

            when "intersection"
              ev.xslt_check_arity!(argc, 2, 2, "set:intersection")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              b = ev.eval_expr(args[1], ctx_node, pos, size)
              return [] unless a.is_a?(Array) && b.is_a?(Array)
              bset = {}.compare_by_identity
              b.each { |n| bset[n] = true }
              a.select { |n| bset[n] }

            when "distinct"
              ev.xslt_check_arity!(argc, 1, 1, "set:distinct")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              return [] unless a.is_a?(Array)
              seen = {}
              out = []
              a.each do |n|
                sv = ev.node_string_value(n)
                unless seen[sv]
                  seen[sv] = true
                  out << n
                end
              end
              out

            when "has-same-node"
              ev.xslt_check_arity!(argc, 2, 2, "set:has-same-node")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              b = ev.eval_expr(args[1], ctx_node, pos, size)
              return false unless a.is_a?(Array) && b.is_a?(Array)
              bset = {}.compare_by_identity
              b.each { |n| bset[n] = true }
              a.any? { |n| bset[n] }

            when "leading"
              ev.xslt_check_arity!(argc, 2, 2, "set:leading")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              b = ev.eval_expr(args[1], ctx_node, pos, size)
              return [] unless a.is_a?(Array) && b.is_a?(Array)
              return a if b.empty?
              target = b[0]
              idx = a.index { |n| n.equal?(target) }
              idx ? a[0, idx] : []

            when "trailing"
              ev.xslt_check_arity!(argc, 2, 2, "set:trailing")
              a = ev.eval_expr(args[0], ctx_node, pos, size)
              b = ev.eval_expr(args[1], ctx_node, pos, size)
              return [] unless a.is_a?(Array) && b.is_a?(Array)
              return a if b.empty?
              target = b[0]
              idx = a.index { |n| n.equal?(target) }
              idx ? a[(idx + 1)..] : []

            else
              raise RuntimeError, "Unregistered function: set:#{local}"
            end
          end
        end
      end
    end
  end
end
