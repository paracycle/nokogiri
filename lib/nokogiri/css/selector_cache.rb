# frozen_string_literal: true

module Nokogiri
  module CSS
    module SelectorCache # :nodoc:
      @cache = {}
      @mutex = Mutex.new

      class << self
        def [](key)
          if !defined?(Ractor) || Ractor.current == Ractor.main
            @mutex.synchronize { @cache[key] }
          else
            (Thread.current[:nokogiri_css_selector_cache] ||= {})[key]
          end
        end

        def []=(key, value)
          if !defined?(Ractor) || Ractor.current == Ractor.main
            @mutex.synchronize { @cache[key] = value }
          else
            (Thread.current[:nokogiri_css_selector_cache] ||= {})[key] = value
          end
        end

        def clear_cache(create_new_object = false)
          if !defined?(Ractor) || Ractor.current == Ractor.main
            @mutex.synchronize do
              if create_new_object
                @cache = {}
              else
                @cache.clear
              end
            end
          else
            if create_new_object
              Thread.current[:nokogiri_css_selector_cache] = {}
            else
              Thread.current[:nokogiri_css_selector_cache]&.clear
            end
          end
        end

        def key(selector:, visitor:)
          [selector, visitor.config]
        end
      end
    end
  end
end
