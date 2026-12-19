# frozen_string_literal: true

require_relative "html4"

module Nokogiri
  HTML = Nokogiri::HTML4

  define_singleton_method(:HTML, Nokogiri.method(:HTML4))
end
