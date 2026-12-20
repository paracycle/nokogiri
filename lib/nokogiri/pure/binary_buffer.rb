# frozen_string_literal: true

module Nokogiri
  module Pure
    # Library-private binary output buffer helper.
    #
    # On Ruby >= 3.4 (where String#append_as_bytes is native), allocates an
    # ordinary Encoding::BINARY String directly and finalizes in-place via
    # force_encoding(Encoding::UTF_8) so hot serialization loops keep native C
    # String#append_as_bytes calls with zero wrapper or subclass overhead.
    #
    # On Ruby 3.2/3.3 (without String#append_as_bytes), allocates a private
    # String subclass without monkey-patching core String, and converts back to
    # an ordinary String (instance_of?(String) == true) with UTF-8 encoding on
    # finalize.
    module BinaryBuffer # :nodoc:
      HAS_APPEND_AS_BYTES = String.method_defined?(:append_as_bytes)

      unless HAS_APPEND_AS_BYTES
        class Fallback < String # :nodoc:
          def initialize(capacity = 0)
            super("", capacity: capacity, encoding: Encoding::BINARY)
          end

          def append_as_bytes(*args)
            i = 0
            n = args.length
            while i < n
              arg = args[i]
              if arg.is_a?(String)
                if arg.bytesize > 0
                  enc = arg.encoding
                  if enc == Encoding::BINARY || (enc.ascii_compatible? && arg.ascii_only?)
                    self << arg
                  else
                    self << arg.b
                  end
                end
              elsif arg.is_a?(Integer)
                self << (arg & 0xff)
              else
                raise TypeError, "wrong argument type #{arg.class} (expected String or Integer)"
              end
              i += 1
            end
            self
          end
        end
      end

      if HAS_APPEND_AS_BYTES
        def self.new(capacity = 0)
          String.new("", capacity: capacity, encoding: Encoding::BINARY)
        end

        def self.to_utf8_string(buf)
          buf.force_encoding(Encoding::UTF_8)
          buf
        end
      else
        def self.new(capacity = 0)
          Fallback.new(capacity)
        end

        def self.to_utf8_string(buf)
          String.new(buf, encoding: Encoding::UTF_8)
        end
      end
    end
  end
end
