# frozen_string_literal: true

module Nokogiri
  module HTML4
    class Builder < Nokogiri::XML::Builder
      def to_html
        @doc.to_html
      end
    end
  end
end
