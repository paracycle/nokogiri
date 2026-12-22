# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Exact port of GNOME libxslt 1.1.45 libexslt/date.c
      # (EXSLT Dates and Times: http://exslt.org/dates-and-times).
      module ExsltDate
        EXSLT_UNKNOWN = 0
        XS_TIME       = 1
        XS_GDAY       = 2
        XS_GMONTH     = 4
        XS_GMONTHDAY  = 6
        XS_GYEAR      = 8
        XS_GYEARMONTH = 12
        XS_DATE       = 14
        XS_DATETIME   = 15

        SECS_PER_MIN    = 60
        MINS_PER_HOUR   = 60
        HOURS_PER_DAY   = 24
        SECS_PER_HOUR   = 3600
        SECS_PER_DAY    = 86_400
        MINS_PER_DAY    = 1440
        DAYS_PER_EPOCH  = 146_097 # 400 * 365 + 100 - 4 + 1
        YEARS_PER_EPOCH = 400

        LONG_MAX   = (1 << 63) - 1
        LONG_MIN   = -(1 << 63)
        LONG_MAX_F = 9_223_372_036_854_775_808.0
        LONG_MIN_F = -9_223_372_036_854_775_808.0
        YEAR_MAX   = LONG_MAX
        YEAR_MIN   = -LONG_MAX + 1

        DAYS_IN_MONTH      = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze
        DAYS_IN_MONTH_LEAP = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze
        DIY_BY_MONTH       = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334].freeze
        DIY_BY_MONTH_LEAP  = [0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335].freeze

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

        DateVal = Struct.new(:type, :year, :mon, :day, :hour, :min, :sec, :tz_flag, :tzo)
        DurVal  = Struct.new(:mon, :day, :sec)

        class << self
          # C truncating integer division / remainder (toward zero)
          def c_div(a, b)
            if a < 0
              -((-a) / b)
            else
              a / b
            end
          end

          def c_mod(a, b)
            a - c_div(a, b) * b
          end

          def leap_year?(y)
            ((y & 3) == 0) && ((y % 25 != 0) || ((y & 15) == 0))
          end

          def max_day_in_month(yr, mon)
            leap_year?(yr) ? DAYS_IN_MONTH_LEAP[mon - 1] : DAYS_IN_MONTH[mon - 1]
          end

          def day_in_year_val(day, mon, yr)
            (leap_year?(yr) ? DIY_BY_MONTH_LEAP[mon - 1] : DIY_BY_MONTH[mon - 1]) + day
          end

          def valid_date?(dt)
            dt.mon >= 1 && dt.mon <= 12 && dt.day >= 1 && dt.day <= max_day_in_month(dt.year, dt.mon)
          end

          def valid_time?(dt)
            dt.hour >= 0 && dt.hour <= 23 &&
              dt.min >= 0 && dt.min <= 59 &&
              dt.sec >= 0.0 && dt.sec < 60.0 &&
              dt.tzo > -1440 && dt.tzo < 1440
          end

          def valid_datetime?(dt)
            valid_date?(dt) && valid_time?(dt)
          end

          def current_dt
            t = Time.now
            tzo = t.utc_offset / 60
            DateVal.new(XS_DATETIME, t.year, t.month, t.day, t.hour, t.min, t.sec.to_f, 1, tzo)
          end

          # --- Parsing ---

          def parse_date(str)
            return nil if str.nil? || str.empty?
            len = str.bytesize
            b0 = str.getbyte(0)

            dt = DateVal.new(EXSLT_UNKNOWN, 0, 1, 1, 0, 0, 0.0, 0, 0)

            # Incomplete dates starting with "--" (gDay, gMonth, gMonthDay)
            if b0 == 45 && len >= 2 && str.getbyte(1) == 45
              pos = 2
              if pos < len && str.getbyte(pos) == 45 # "---DD" (xs:gDay)
                pos += 1
                day, pos = parse_2_digits(str, pos, 1, 31)
                return nil unless day
                dt.day = day
                pos = parse_tz(dt, str, pos)
                return nil unless pos && pos == len
                dt.type = XS_GDAY
                return dt
              end

              mon, pos = parse_2_digits(str, pos, 1, 12)
              return nil unless mon
              dt.mon = mon
              return nil unless pos < len && str.getbyte(pos) == 45
              pos += 1

              if pos < len && str.getbyte(pos) == 45 # "--MM--" (xs:gMonth)
                pos += 1
                pos = parse_tz(dt, str, pos)
                return nil unless pos && pos == len
                dt.type = XS_GMONTH
                return dt
              end

              # "--MM-DD" (xs:gMonthDay)
              day, pos = parse_2_digits(str, pos, 1, 31)
              return nil unless day
              dt.day = day
              pos = parse_tz(dt, str, pos)
              return nil unless pos && pos == len
              dt.type = XS_GMONTHDAY
              return dt
            end

            # Try xs:time first if starts with digit
            if b0 >= 48 && b0 <= 57
              tpos = parse_time_into(dt, str, 0)
              if tpos
                tzpos = parse_tz(dt, str, tpos)
                if tzpos && tzpos == len
                  dt.type = XS_TIME
                  return dt
                end
              end
            end

            # Fallback: right-truncated date (gYear, gYearMonth, date, dateTime)
            dt = DateVal.new(EXSLT_UNKNOWN, 0, 1, 1, 0, 0, 0.0, 0, 0)
            pos = parse_gyear_into(dt, str, 0)
            return nil unless pos

            if is_tzo_at?(str, pos)
              tzpos = parse_tz(dt, str, pos)
              if tzpos && tzpos == len
                dt.type = XS_GYEAR
                return dt
              end
            end

            return nil unless pos < len && str.getbyte(pos) == 45 # '-'
            pos += 1

            mon, pos = parse_2_digits(str, pos, 1, 12)
            return nil unless mon
            dt.mon = mon

            if is_tzo_at?(str, pos)
              tzpos = parse_tz(dt, str, pos)
              if tzpos && tzpos == len
                dt.type = XS_GYEARMONTH
                return dt
              end
            end

            return nil unless pos < len && str.getbyte(pos) == 45 # '-'
            pos += 1

            day, pos = parse_2_digits(str, pos, 1, 31)
            return nil unless day
            dt.day = day
            return nil unless valid_date?(dt)

            if is_tzo_at?(str, pos)
              tzpos = parse_tz(dt, str, pos)
              if tzpos && tzpos == len
                dt.type = XS_DATE
                return dt
              end
            end

            return nil unless pos < len && str.getbyte(pos) == 84 # 'T'
            pos += 1

            pos = parse_time_into(dt, str, pos)
            return nil unless pos
            pos = parse_tz(dt, str, pos)
            return nil unless pos && pos == len && valid_datetime?(dt)

            dt.type = XS_DATETIME
            dt
          end

          def is_tzo_at?(str, pos)
            return true if pos >= str.bytesize
            b = str.getbyte(pos)
            b == 90 || b == 43 || b == 45 # 'Z', '+', '-'
          end

          def parse_2_digits(str, pos, min_v, max_v)
            return [nil, pos] if pos + 2 > str.bytesize
            b0 = str.getbyte(pos)
            b1 = str.getbyte(pos + 1)
            return [nil, pos] if b0 < 48 || b0 > 57 || b1 < 48 || b1 > 57
            val = (b0 - 48) * 10 + (b1 - 48)
            return [nil, pos] if val < min_v || val > max_v
            [val, pos + 2]
          end

          def parse_gyear_into(dt, str, pos)
            len = str.bytesize
            return nil if pos >= len
            b = str.getbyte(pos)
            return nil unless (b >= 48 && b <= 57) || b == 45 || b == 43

            isneg = false
            if b == 45 # '-'
              isneg = true
              pos += 1
            end

            first_pos = pos
            yr = 0
            digcnt = 0
            while pos < len
              c = str.getbyte(pos)
              break if c < 48 || c > 57
              return nil if yr >= YEAR_MAX / 10
              yr = yr * 10 + (c - 48)
              pos += 1
              digcnt += 1
            end

            return nil if digcnt < 4 || (digcnt > 4 && str.getbyte(first_pos) == 48)
            return nil if yr == 0

            dt.year = isneg ? (-yr + 1) : yr
            pos
          end

          def parse_time_into(dt, str, pos)
            len = str.bytesize
            hr, pos = parse_2_digits(str, pos, 0, 23)
            return nil unless hr
            return nil unless pos < len && str.getbyte(pos) == 58 # ':'
            pos += 1

            mi, pos = parse_2_digits(str, pos, 0, 59)
            return nil unless mi
            return nil unless pos < len && str.getbyte(pos) == 58 # ':'
            pos += 1

            sec_int, pos = parse_2_digits(str, pos, 0, 99)
            return nil unless sec_int
            sec = sec_int.to_f
            if pos < len && str.getbyte(pos) == 46 # '.'
              pos += 1
              return nil if pos >= len
              c = str.getbyte(pos)
              return nil if c < 48 || c > 57
              mult = 1.0
              while pos < len
                c = str.getbyte(pos)
                break if c < 48 || c > 57
                mult /= 10.0
                sec += (c - 48) * mult
                pos += 1
              end
            end
            return nil unless sec >= 0.0 && sec < 60.0

            dt.hour = hr
            dt.min = mi
            dt.sec = sec
            pos
          end

          def parse_tz(dt, str, pos)
            len = str.bytesize
            if pos >= len
              dt.tz_flag = 0
              dt.tzo = 0
              return pos
            end

            b = str.getbyte(pos)
            if b == 90 # 'Z'
              dt.tz_flag = 1
              dt.tzo = 0
              return pos + 1
            elsif b == 43 || b == 45 # '+' or '-'
              isneg = (b == 45)
              pos += 1
              hh, pos = parse_2_digits(str, pos, 0, 23)
              return nil unless hh
              return nil unless pos < len && str.getbyte(pos) == 58 # ':'
              pos += 1
              mm, pos = parse_2_digits(str, pos, 0, 59)
              return nil unless mm
              tzo = hh * 60 + mm
              tzo = -tzo if isneg
              return nil unless tzo > -1440 && tzo < 1440
              dt.tz_flag = 0
              dt.tzo = tzo
              return pos
            end
            nil
          end

          DURATION_DESIG = [89, 77, 68, 72, 77, 83].freeze # Y, M, D, H, M, S

          def parse_duration(str)
            return nil if str.nil? || str.empty?
            len = str.bytesize
            pos = 0
            isneg = false
            if str.getbyte(pos) == 45 # '-'
              isneg = true
              pos += 1
            end
            return nil unless pos < len && str.getbyte(pos) == 80 # 'P'
            pos += 1
            return nil if pos >= len

            mon = 0
            day = 0
            secs = 0
            sec_frac = 0.0
            seq = 0

            while pos < len
              return nil if seq >= 6

              if str.getbyte(pos) == 84 # 'T'
                return nil if seq > 3
                pos += 1
                seq = 3
              elsif seq == 3
                return nil
              end

              num = 0
              has_digits = false
              has_frac = false

              while pos < len
                c = str.getbyte(pos)
                break if c < 48 || c > 57
                digit = c - 48
                return nil if num > LONG_MAX / 10
                num *= 10
                return nil if num > LONG_MAX - digit
                num += digit
                has_digits = true
                pos += 1
              end

              if pos < len && str.getbyte(pos) == 46 # '.'
                pos += 1
                has_frac = true
                mult = 1.0
                while pos < len
                  c = str.getbyte(pos)
                  break if c < 48 || c > 57
                  mult /= 10.0
                  sec_frac += (c - 48) * mult
                  has_digits = true
                  pos += 1
                end
              end

              return nil if pos >= len
              b = str.getbyte(pos)
              while b != DURATION_DESIG[seq]
                seq += 1
                return nil if seq == 3 || seq == 6
              end
              pos += 1

              return nil if !has_digits || (has_frac && seq != 5)

              case seq
              when 0 # Y
                return nil if num > LONG_MAX / 12
                mon = num * 12
              when 1 # M
                return nil if mon > LONG_MAX - num
                mon += num
              when 2 # D
                day = num
              when 3 # H
                d = num / HOURS_PER_DAY
                return nil if day > LONG_MAX - d
                day += d
                secs = (num % HOURS_PER_DAY) * SECS_PER_HOUR
              when 4 # M
                d = num / MINS_PER_DAY
                return nil if day > LONG_MAX - d
                day += d
                secs += (num % MINS_PER_DAY) * SECS_PER_MIN
              when 5 # S
                d = num / SECS_PER_DAY
                return nil if day > LONG_MAX - d
                day += d
                secs += num % SECS_PER_DAY
              end

              seq += 1
            end

            d = secs / SECS_PER_DAY
            return nil if day > LONG_MAX - d
            day += d
            sec_total = (secs % SECS_PER_DAY) + sec_frac

            if isneg
              mon = -mon
              day = -day
              if sec_total != 0.0
                sec_total = SECS_PER_DAY - sec_total
                day -= 1
              end
            end

            DurVal.new(mon, day, sec_total)
          end

          # --- Formatting ---

          def format_gyear(yr)
            neg = yr <= 0
            y = neg ? (-yr + 1) : yr
            s = y.to_s
            s = s.rjust(4, "0") if s.length < 4
            neg ? "-#{s}" : s
          end

          def format_2(n)
            format("%02d", n)
          end

          def format_nanoseconds(nsecs)
            return "" if nsecs <= 0
            s = format(".%09d", nsecs)
            s.sub(/0+\z/, "")
          end

          def format_time_part(dt)
            tmp = dt.sec.floor
            int_secs = tmp.to_i
            nsecs = ((dt.sec - tmp) * 1_000_000_000.0 + 0.5).floor.to_i
            nsecs = 999_999_999 if nsecs > 999_999_999
            "#{format_2(dt.hour)}:#{format_2(dt.min)}:#{format_2(int_secs)}#{format_nanoseconds(nsecs)}"
          end

          def format_tz(tzo)
            return "Z" if tzo == 0
            atzo = tzo < 0 ? -tzo : tzo
            sign = tzo < 0 ? "-" : "+"
            "#{sign}#{format_2(atzo / 60)}:#{format_2(atzo % 60)}"
          end

          def format_date_time(dt)
            return "" unless dt && valid_datetime?(dt)
            "#{format_gyear(dt.year)}-#{format_2(dt.mon)}-#{format_2(dt.day)}T#{format_time_part(dt)}#{format_tz(dt.tzo)}"
          end

          def format_date_only(dt)
            return "" unless dt && valid_datetime?(dt)
            s = "#{format_gyear(dt.year)}-#{format_2(dt.mon)}-#{format_2(dt.day)}"
            s << format_tz(dt.tzo) if dt.tz_flag != 0 || dt.tzo != 0
            s
          end

          def format_time_only(dt)
            return "" unless dt && valid_time?(dt)
            s = format_time_part(dt)
            s << format_tz(dt.tzo) if dt.tz_flag != 0 || dt.tzo != 0
            s
          end

          def format_dt(dt)
            return "" unless dt
            case dt.type
            when XS_DATETIME then format_date_time(dt)
            when XS_DATE     then format_date_only(dt)
            when XS_TIME     then format_time_only(dt)
            else
              if (dt.type & XS_GYEAR) != 0
                s = format_gyear(dt.year)
                s << "-#{format_2(dt.mon)}" if dt.type == XS_GYEARMONTH
                s << format_tz(dt.tzo) if dt.tz_flag != 0 || dt.tzo != 0
                s
              else
                ""
              end
            end
          end

          def format_duration(dur)
            return "" unless dur
            return "P0D" if dur.sec == 0.0 && dur.day == 0 && dur.mon == 0

            secs = dur.sec
            days = dur.day
            months = dur.mon
            neg = false

            if days < 0
              if secs != 0.0
                secs = SECS_PER_DAY - secs
                days += 1
              end
              days = -days
              neg = true
            end
            if months < 0
              months = -months
              neg = true
            end

            buf = neg ? +"-P" : +"P"
            if months >= 12
              years = months / 12
              months -= years * 12
              buf << "#{years}Y"
            end
            buf << "#{months}M" if months != 0
            buf << "#{days}D" if days != 0

            tmp = secs.floor
            int_secs = tmp.to_i
            nsecs = ((secs - tmp) * 1_000_000_000.0 + 0.5).floor.to_i
            if nsecs >= 1_000_000_000
              nsecs -= 1_000_000_000
              int_secs += 1
            end

            if int_secs > 0 || nsecs > 0
              buf << "T"
              if int_secs >= SECS_PER_HOUR
                hours = int_secs / SECS_PER_HOUR
                int_secs -= hours * SECS_PER_HOUR
                buf << "#{hours}H"
              end
              if int_secs >= SECS_PER_MIN
                mins = int_secs / SECS_PER_MIN
                int_secs -= mins * SECS_PER_MIN
                buf << "#{mins}M"
              end
              if int_secs > 0 || nsecs > 0
                buf << "#{int_secs}#{format_nanoseconds(nsecs)}S"
              end
            end

            buf
          end

          # --- Calendar & Arithmetic ---

          def cast_ym_to_days(dt)
            y = dt.year
            if y <= 0
              ((y - 1) * 365) + (c_div(y, 4) - c_div(y, 100) + c_div(y, 400)) +
                day_in_year_val(0, dt.mon, y) - 1
            else
              ((y - 1) * 365) + (c_div(y - 1, 4) - c_div(y - 1, 100) + c_div(y - 1, 400)) +
                day_in_year_val(0, dt.mon, y)
            end
          end

          def time_to_number(dt)
            (dt.hour * SECS_PER_HOUR + dt.min * SECS_PER_MIN).to_f + dt.sec
          end

          def truncate_date(dt, type)
            if (type & XS_TIME) != XS_TIME
              dt.hour = 0
              dt.min = 0
              dt.sec = 0.0
            end
            dt.day = 1 if (type & XS_GDAY) != XS_GDAY
            dt.mon = 1 if (type & XS_GMONTH) != XS_GMONTH
            dt.year = 0 if (type & XS_GYEAR) != XS_GYEAR
            dt.type = type
            dt
          end

          # Returns Sunday = 0 .. Saturday = 6 (matches _exsltDateDayInWeek)
          def day_in_week_0(yday, yr)
            if yr <= 0
              r = c_mod(c_mod(yr, 7) - 2 + (c_div(yr, 4) - c_div(yr, 100) + c_div(yr, 400)) + yday, 7)
              r += 7 if r < 0
              r
            else
              r = c_mod((c_mod(yr, 7) - 1) + (c_div(yr - 1, 4) - c_div(yr - 1, 100) + c_div(yr - 1, 400)) + yday, 7)
              r += 7 if r < 0
              r
            end
          end

          def date_add_calc(dt, dur)
            return nil unless dt && dur
            ret = DateVal.new(dt.type, 0, 1, 1, 0, 0, 0.0, dt.tz_flag, dt.tzo)

            # month
            temp = dt.mon + c_mod(dur.mon, 12)
            carry = c_div(dur.mon, 12)
            if temp < 1
              temp += 12
              carry -= 1
            elsif temp > 12
              temp -= 12
              carry += 1
            end
            ret.mon = temp

            # year (with epochs from dur.day)
            carry += c_div(dur.day, DAYS_PER_EPOCH) * YEARS_PER_EPOCH
            if (carry > 0 && dt.year > YEAR_MAX - carry) ||
               (carry < 0 && dt.year < YEAR_MIN - carry)
              return nil
            end
            ret.year = dt.year + carry

            # seconds (dur.sec >= 0.0 always)
            sum = dt.sec + dur.sec
            ret.sec = sum % 60.0
            carry = (sum / 60.0).truncate

            # minute
            temp = dt.min + c_mod(carry, 60)
            carry = c_div(carry, 60)
            if temp >= 60
              temp -= 60
              carry += 1
            end
            ret.min = temp

            # hours
            temp = dt.hour + c_mod(carry, 24)
            carry = c_div(carry, 24)
            if temp >= 24
              temp -= 24
              carry += 1
            end
            ret.hour = temp

            # days
            max_d = max_day_in_month(ret.year, ret.mon)
            temp = if dt.day > max_d
              max_d
            elsif dt.day < 1
              1
            else
              dt.day
            end
            temp += c_mod(dur.day, DAYS_PER_EPOCH) + carry

            while true
              if temp < 1
                if ret.mon > 1
                  ret.mon -= 1
                else
                  return nil if ret.year == YEAR_MIN
                  ret.mon = 12
                  ret.year -= 1
                end
                temp += max_day_in_month(ret.year, ret.mon)
              elsif temp > max_day_in_month(ret.year, ret.mon)
                temp -= max_day_in_month(ret.year, ret.mon)
                if ret.mon < 12
                  ret.mon += 1
                else
                  return nil if ret.year == YEAR_MAX
                  ret.mon = 1
                  ret.year += 1
                end
              else
                break
              end
            end
            ret.day = temp

            # Promote type if needed
            if ret.type != XS_DATETIME
              if ret.hour != 0 || ret.min != 0 || ret.sec != 0.0
                ret.type = XS_DATETIME
              elsif ret.type != XS_DATE
                if ret.day != 1
                  ret.type = XS_DATE
                elsif ret.type != XS_GYEARMONTH && ret.mon != 1
                  ret.type = XS_GYEARMONTH
                end
              end
            end

            ret
          end

          def date_diff_calc(x, y, force_days)
            return nil unless x && y
            return nil if x.type < XS_GYEAR || x.type > XS_DATETIME
            return nil if y.type < XS_GYEAR || y.type > XS_DATETIME

            x = x.dup
            y = y.dup
            if x.type != y.type
              if x.type < y.type
                truncate_date(y, x.type)
              else
                truncate_date(x, y.type)
              end
            end

            if (x.type == XS_GYEAR || x.type == XS_GYEARMONTH) && !force_days
              if x.year >= LONG_MAX / 24 || x.year <= LONG_MIN / 24 ||
                 y.year >= LONG_MAX / 24 || y.year <= LONG_MIN / 24
                return nil
              end
              DurVal.new((y.year - x.year) * 12 + (y.mon - x.mon), 0, 0.0)
            else
              if x.year > LONG_MAX / 731 || x.year < LONG_MIN / 731 ||
                 y.year > LONG_MAX / 731 || y.year < LONG_MIN / 731
                return nil
              end
              sec = time_to_number(y) - time_to_number(x)
              sec += (x.tzo - y.tzo) * SECS_PER_MIN
              carry = (sec / SECS_PER_DAY).floor.to_i
              sec -= carry * SECS_PER_DAY

              day = cast_ym_to_days(y) - cast_ym_to_days(x)
              day += y.day - x.day
              day += carry
              DurVal.new(0, day, sec)
            end
          end

          def add_dur_calc(x, y)
            if (x.mon > 0 && y.mon > LONG_MAX - x.mon) ||
               (x.mon < 0 && y.mon <= LONG_MIN - x.mon)
              return nil
            end
            mon = x.mon + y.mon

            if (x.day > 0 && y.day > LONG_MAX - x.day) ||
               (x.day < 0 && y.day <= LONG_MIN - x.day)
              return nil
            end
            day = x.day + y.day

            sec = x.sec + y.sec
            if sec >= SECS_PER_DAY
              return nil if day == LONG_MAX
              sec -= SECS_PER_DAY
              day += 1
            end

            if day >= 0
              return nil if (day > 0 || sec > 0.0) && mon < 0
            else
              return nil if mon > 0
            end

            DurVal.new(mon, day, sec)
          end

          # --- Public EXSLT date:* Functions ---

          def fn_date_time
            format_date_time(current_dt)
          end

          def fn_date(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return "" unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)
            format_date_only(dt)
          end

          def fn_time(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return "" unless dt && (dt.type == XS_DATETIME || dt.type == XS_TIME)
            format_time_only(dt)
          end

          def fn_year(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type & XS_GYEAR) != 0
            y = dt.year <= 0 ? (dt.year - 1) : dt.year
            y.to_f
          end

          def fn_leap_year(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type & XS_GYEAR) != 0
            leap_year?(dt.year)
          end

          def fn_month_in_year(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type & XS_GMONTH) != 0
            dt.mon.to_f
          end

          def fn_month_name(str = nil)
            m = fn_month_in_year(str)
            m.nan? ? "" : (MONTH_NAMES[m.to_i] || "")
          end

          def fn_month_abbreviation(str = nil)
            m = fn_month_in_year(str)
            m.nan? ? "" : (MONTH_ABBRS[m.to_i] || "")
          end

          def fn_day_in_year(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)
            day_in_year_val(dt.day, dt.mon, dt.year).to_f
          end

          def fn_day_in_month(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type & XS_GDAY) != 0
            dt.day.to_f
          end

          def fn_day_of_week_in_month(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)
            (((dt.day - 1) / 7) + 1).to_f
          end

          def fn_day_in_week(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)
            diy = day_in_year_val(dt.day, dt.mon, dt.year)
            (day_in_week_0(diy, dt.year) + 1).to_f
          end

          def fn_day_name(str = nil)
            d = fn_day_in_week(str)
            d.nan? ? "" : (DAY_NAMES[d.to_i] || "")
          end

          def fn_day_abbreviation(str = nil)
            d = fn_day_in_week(str)
            d.nan? ? "" : (DAY_ABBRS[d.to_i] || "")
          end

          def fn_week_in_year(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)

            diy = day_in_year_val(dt.day, dt.mon, dt.year)
            diw = (day_in_week_0(diy, dt.year) + 6) % 7 # Monday = 0
            diy += (3 - diw) # Shift to Thursday
            if diy < 1
              yr = dt.year - 1
              yr -= 1 if yr == 0
              diy = day_in_year_val(31, 12, yr) + diy
            elsif diy > day_in_year_val(31, 12, dt.year)
              diy -= day_in_year_val(31, 12, dt.year)
            end
            (((diy - 1) / 7) + 1).to_f
          end

          def fn_week_in_month(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_DATE)

            fdiy = day_in_year_val(1, dt.mon, dt.year)
            fdiw = (day_in_week_0(fdiy, dt.year) + 6) % 7
            (((dt.day + fdiw - 1) / 7) + 1).to_f
          end

          def fn_hour_in_day(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_TIME)
            dt.hour.to_f
          end

          def fn_minute_in_hour(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_TIME)
            dt.min.to_f
          end

          def fn_second_in_minute(str = nil)
            dt = str.nil? ? current_dt : parse_date(str)
            return Float::NAN unless dt && (dt.type == XS_DATETIME || dt.type == XS_TIME)
            dt.sec
          end

          def fn_seconds(str = nil)
            dt = nil
            dur = nil
            if str.nil?
              dt = current_dt
            else
              dt = parse_date(str)
              dur = parse_duration(str) unless dt
            end

            if dt && dt.type >= XS_GYEAR
              epoch = DateVal.new(XS_DATETIME, 1970, 1, 1, 0, 0, 0.0, 1, 0)
              diff = date_diff_calc(epoch, dt, true)
              return Float::NAN unless diff
              diff.day.to_f * SECS_PER_DAY + diff.sec
            elsif dur && dur.mon == 0
              dur.day.to_f * SECS_PER_DAY + dur.sec
            else
              Float::NAN
            end
          end

          def fn_duration(secs_val = nil)
            secs = secs_val.nil? ? fn_seconds(nil) : secs_val
            return "" if secs.nil? || secs.nan? || secs.infinite?

            days = (secs / SECS_PER_DAY).floor
            return "" if days <= LONG_MIN_F || days >= LONG_MAX_F

            d_int = days.to_i
            dur = DurVal.new(0, d_int, secs - d_int.to_f * SECS_PER_DAY)
            format_duration(dur)
          end

          def fn_difference(xstr, ystr)
            x = parse_date(xstr)
            y = parse_date(ystr)
            return "" unless x && y
            return "" if x.type < XS_GYEAR || x.type > XS_DATETIME
            return "" if y.type < XS_GYEAR || y.type > XS_DATETIME

            dur = date_diff_calc(x, y, false)
            dur ? format_duration(dur) : ""
          end

          def fn_add(dt_str, dur_str)
            dt = parse_date(dt_str)
            return "" unless dt && dt.type >= XS_GYEAR && dt.type <= XS_DATETIME
            dur = parse_duration(dur_str)
            return "" unless dur

            res = date_add_calc(dt, dur)
            res ? format_dt(res) : ""
          end

          def fn_add_duration(s1, s2)
            d1 = parse_duration(s1)
            d2 = parse_duration(s2)
            return "" unless d1 && d2

            res = add_dur_calc(d1, d2)
            res ? format_duration(res) : ""
          end

          def fn_sum(nodes, ev)
            return "" unless nodes.is_a?(Array) && !nodes.empty?
            total = DurVal.new(0, 0, 0.0)
            i = 0
            len = nodes.length
            while i < len
              s = ev.node_string_value(nodes[i])
              d = parse_duration(s)
              return "" unless d
              total = add_dur_calc(total, d)
              return "" unless total
              i += 1
            end
            format_duration(total)
          end
        end
      end
    end
  end
end
