# frozen_string_literal: true

module Nokogiri
  class EncodingHandler
    USEFUL_ALIASES = {
      "ISO-2022-JP" => "ISO-2022-JP",
      "NOKOGIRI-SENTINEL" => "ISO-2022-JP",
      "Windows-31J" => "CP932",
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
        target = @aliases[key.upcase] || key
        Encoding.find(target)
      rescue ArgumentError
        nil
      end
    end

    attr_reader :name

    def initialize(name)
      @name = name
    end
  end
end

Nokogiri::EncodingHandler.install_default_aliases
