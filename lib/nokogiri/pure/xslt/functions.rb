# frozen_string_literal: true

require "date"
require "time"
require "uri"

module Nokogiri
  module Pure
    module XSLT
      # W3C XSLT 1.0 functions, EXSLT libraries (common, functions, math, dates-and-times,
      # strings, sets), and Nokogiri::XSLT custom Ruby extension function dispatch.
      module Functions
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
          "hour-in-day" => true, "minute-in-hour" => true, "second-in-minute" => true,
          "leap-year" => true, "month-name" => true, "month-abbreviation" => true,
          "day-name" => true, "day-abbreviation" => true, "seconds" => true,
          "duration" => true, "difference" => true, "add" => true, "add-duration" => true,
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

            # 3. Built-in EXSLT namespaces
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
                ent.system_id || ""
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
              when EXSLT_COMMON then EXSLT_COMMON_FUNCS.key?(loc)
              when EXSLT_MATH   then EXSLT_MATH_FUNCS.key?(loc)
              when EXSLT_DATE   then EXSLT_DATE_FUNCS.key?(loc)
              when EXSLT_STR    then EXSLT_STR_FUNCS.key?(loc)
              when EXSLT_SET    then EXSLT_SET_FUNCS.key?(loc)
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
              return false unless uri
              if uri == XSLT_NS
                Compiler::STANDARD_INSTRUCTIONS.key?(loc)
              elsif uri == EXSLT_FUNC
                loc == "function" || loc == "result"
              else
                false
              end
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

            is_neg = num < 0.0 || (num == 0.0 && (1.0 / num) < 0.0)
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
            grp_size = pos[:group_size]

            factor = 10**max_frac
            rat = scaled.rationalize(1e-15) * factor
            rounded_int = rat.round(half: :even).to_i

            # Handle -0.0 when rounded to 0 without explicit negative subpattern
            if rounded_int == 0 && !is_neg
              prefix = pos[:prefix]
            end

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

            # If both int_str and frac_str ended up empty (e.g. format "#" on 0), emit "0"
            int_str = "0" if int_str.empty? && frac_str.empty?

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
                  int_slots_since_grp += 1
                end
              else
                break
              end
              i += 1
            end

            if !has_digit_slot || last_was_grp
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
              min_frac: min_frac,
              max_frac: max_frac,
              group_size: group_size,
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
              Time.now.iso8601

            when "date"
              ev.xslt_check_arity!(argc, 0, 1, "date:date")
              if argc == 0
                Time.now.strftime("%Y-%m-%d")
              else
                dt = parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
                dt && dt[:date] ? "#{dt[:date].strftime("%Y-%m-%d")}#{dt[:tz]}" : ""
              end

            when "time"
              ev.xslt_check_arity!(argc, 0, 1, "date:time")
              if argc == 0
                Time.now.strftime("%H:%M:%S%:z")
              else
                dt = parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
                dt ? "#{dt[:time_str]}#{dt[:tz]}" : ""
              end

            when "year"
              ev.xslt_check_arity!(argc, 0, 1, "date:year")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:year] ? dt[:year].to_f : Float::NAN

            when "month-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-in-year")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:month] ? dt[:month].to_f : Float::NAN

            when "day-in-month"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-month")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:day] ? dt[:day].to_f : Float::NAN

            when "day-in-week"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-week")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:date] ? (dt[:date].wday + 1).to_f : Float::NAN

            when "day-of-week-in-month"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-of-week-in-month")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:day] ? (((dt[:day] - 1) / 7) + 1).to_f : Float::NAN

            when "day-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-in-year")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:date] ? dt[:date].yday.to_f : Float::NAN

            when "week-in-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:week-in-year")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:date] ? dt[:date].cweek.to_f : Float::NAN

            when "hour-in-day"
              ev.xslt_check_arity!(argc, 0, 1, "date:hour-in-day")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:hour] ? dt[:hour].to_f : Float::NAN

            when "minute-in-hour"
              ev.xslt_check_arity!(argc, 0, 1, "date:minute-in-hour")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:min] ? dt[:min].to_f : Float::NAN

            when "second-in-minute"
              ev.xslt_check_arity!(argc, 0, 1, "date:second-in-minute")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:sec] ? dt[:sec].to_f : Float::NAN

            when "leap-year"
              ev.xslt_check_arity!(argc, 0, 1, "date:leap-year")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:year] ? Date.leap?(dt[:year]) : false

            when "month-name"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-name")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:month] ? (MONTH_NAMES[dt[:month]] || "") : ""

            when "month-abbreviation"
              ev.xslt_check_arity!(argc, 0, 1, "date:month-abbreviation")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:month] ? (MONTH_ABBRS[dt[:month]] || "") : ""

            when "day-name"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-name")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:date] ? (DAY_NAMES[dt[:date].wday + 1] || "") : ""

            when "day-abbreviation"
              ev.xslt_check_arity!(argc, 0, 1, "date:day-abbreviation")
              dt = (argc == 0) ? current_exslt_dt : parse_exslt_date(ev.eval_to_string(args[0], ctx_node, pos, size))
              dt && dt[:date] ? (DAY_ABBRS[dt[:date].wday + 1] || "") : ""

            when "seconds"
              ev.xslt_check_arity!(argc, 0, 1, "date:seconds")
              if argc == 0
                Time.now.to_i.to_f
              else
                s = ev.eval_to_string(args[0], ctx_node, pos, size)
                parse_duration_seconds(s)
              end

            when "duration"
              ev.xslt_check_arity!(argc, 0, 1, "date:duration")
              secs = (argc == 0) ? Time.now.to_i : ev.to_number(ev.eval_expr(args[0], ctx_node, pos, size))
              return "" if secs.is_a?(Float) && (secs.nan? || secs.infinite?)
              format_duration(secs)

            when "difference"
              ev.xslt_check_arity!(argc, 2, 2, "date:difference")
              t1 = parse_time_obj(ev.eval_to_string(args[0], ctx_node, pos, size))
              t2 = parse_time_obj(ev.eval_to_string(args[1], ctx_node, pos, size))
              (t1 && t2) ? format_duration(t2 - t1) : ""

            when "add"
              ev.xslt_check_arity!(argc, 2, 2, "date:add")
              t1 = parse_time_obj(ev.eval_to_string(args[0], ctx_node, pos, size))
              secs = parse_duration_seconds(ev.eval_to_string(args[1], ctx_node, pos, size))
              (t1 && !secs.nan?) ? (t1 + secs).iso8601 : ""

            when "add-duration"
              ev.xslt_check_arity!(argc, 2, 2, "date:add-duration")
              s1 = parse_duration_seconds(ev.eval_to_string(args[0], ctx_node, pos, size))
              s2 = parse_duration_seconds(ev.eval_to_string(args[1], ctx_node, pos, size))
              (!s1.nan? && !s2.nan?) ? format_duration(s1 + s2) : ""

            else
              raise RuntimeError, "Unregistered function: date:#{local}"
            end
          end

          def current_exslt_dt
            t = Time.now
            {
              year: t.year, month: t.month, day: t.day,
              hour: t.hour, min: t.min, sec: t.sec,
              date: Date.new(t.year, t.month, t.day),
              time_str: t.strftime("%H:%M:%S"),
              tz: t.strftime("%:z"),
            }
          end

          def parse_exslt_date(str)
            s = str.strip
            if (m = /\A(-?\d{4,})(?:-(\d{2})(?:-(\d{2}))?)?(?:T(\d{2}):(\d{2}):(\d{2}(?:\.\d+)?))?(Z|[+-]\d{2}:\d{2})?\z/.match(s))
              y = m[1].to_i
              mo = m[2]&.to_i
              d = m[3]&.to_i
              h = m[4]&.to_i
              mi = m[5]&.to_i
              se = m[6]&.to_f
              tz = m[7] || ""
              date_obj = (mo && d) ? Date.new(y, mo, d) : nil
              tstr = (h && mi && se) ? format("%02d:%02d:%02d", h, mi, se.to_i) : "00:00:00"
              {
                year: y, month: mo, day: d, hour: h, min: mi, sec: se,
                date: date_obj, time_str: tstr, tz: tz,
              }
            end
          rescue ArgumentError
            nil
          end

          def parse_time_obj(str)
            Time.iso8601(str.strip)
          rescue ArgumentError
            begin
              d = Date.iso8601(str.strip)
              Time.utc(d.year, d.month, d.day)
            rescue ArgumentError
              nil
            end
          end

          def parse_duration_seconds(str)
            if (m = /\A(-)?P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?\z/.match(str.strip))
              sign = m[1] ? -1.0 : 1.0
              return Float::NAN if m[2] || m[3] # Years/months have variable seconds
              total = (m[4].to_i * 86_400) + (m[5].to_i * 3600) + (m[6].to_i * 60) + (m[7] ? m[7].to_f : 0.0)
              sign * total
            else
              t = parse_time_obj(str)
              t ? t.to_f : Float::NAN
            end
          end

          def format_duration(secs)
            neg = secs < 0
            rem = secs.abs
            days = (rem / 86_400).to_i
            rem -= days * 86_400
            hours = (rem / 3600).to_i
            rem -= hours * 3600
            mins = (rem / 60).to_i
            rem -= mins * 60
            buf = neg ? +"-P" : +"P"
            buf << "#{days}D" if days > 0
            if hours > 0 || mins > 0 || rem > 0 || days == 0
              buf << "T"
              buf << "#{hours}H" if hours > 0
              buf << "#{mins}M" if mins > 0
              if rem > 0 || (days == 0 && hours == 0 && mins == 0)
                buf << ((rem == rem.to_i) ? "#{rem.to_i}S" : "#{rem}S")
              end
            end
            buf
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
              parts = pat.empty? ? str.chars : str.split(pat, -1)
              parts.map do |tok|
                el = XML::Element._fast_new(doc, "token", 0)
                el._append_child_fast(XML::Text._fast_new(doc, tok, 0)) unless tok.empty?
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
              search = ev.eval_to_string(args[1], ctx_node, pos, size)
              repl = ev.eval_to_string(args[2], ctx_node, pos, size)
              search.empty? ? str : str.gsub(search, repl)

            when "encode-uri"
              ev.xslt_check_arity!(argc, 2, 3, "str:encode-uri")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              escape_reserved = ev.to_boolean(ev.eval_expr(args[1], ctx_node, pos, size))
              if escape_reserved
                URI.encode_www_form_component(str).gsub("+", "%20")
              else
                URI::DEFAULT_PARSER.escape(str)
              end

            when "decode-uri"
              ev.xslt_check_arity!(argc, 1, 2, "str:decode-uri")
              str = ev.eval_to_string(args[0], ctx_node, pos, size)
              URI::DEFAULT_PARSER.unescape(str)

            else
              raise RuntimeError, "Unregistered function: str:#{local}"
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
