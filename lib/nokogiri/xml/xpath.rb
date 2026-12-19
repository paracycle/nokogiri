# frozen_string_literal: true

module Nokogiri
  module XML
    module XPath
      GLOBAL_SEARCH_PREFIX  = "//"
      ROOT_SEARCH_PREFIX    = "/"
      CURRENT_SEARCH_PREFIX = "./"
      SUBTREE_SEARCH_PREFIX = ".//"
    end
  end
end

require_relative "xpath/syntax_error"
