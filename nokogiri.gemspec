# coding: utf-8
# frozen_string_literal: true

begin
  require File.expand_path(File.join(File.dirname(__FILE__), "lib/nokogiri/version/constant"))
rescue LoadError
  puts "WARNING: Could not load Nokogiri::VERSION"
end

Gem::Specification.new do |spec|
  spec.name = "nokogiri"
  spec.version = defined?(Nokogiri::VERSION) ? Nokogiri::VERSION : "0.0.0"

  spec.summary = "Pure-Ruby Nokogiri (鋸): XML, HTML4, HTML5, CSS, XPath, SAX, Reader, XSLT, and Schema engines in pure Ruby."
  spec.description = <<~EOF
    Pure-Ruby port of Nokogiri (鋸) with zero C extensions and zero runtime dependencies.
    Provides drop-in compatibility for XML, HTML4, WHATWG HTML5, CSS3 selectors, XPath 1.0,
    SAX/Push parsers, Pull Reader, C14N, XInclude, XSD/RelaxNG/DTD validation, and XSLT 1.0,
    architected for Ruby's ZJIT compiler.
  EOF

  spec.authors = [
    "Ufuk Kayserilioglu",
    "Mike Dalessio",
    "Aaron Patterson",
    "Yoko Harada",
    "Akinori MUSHA",
    "John Shahid",
    "Karol Bucek",
    "Sam Ruby",
    "Craig Barnes",
    "Stephen Checkoway",
    "Lars Kanis",
    "Sergio Arbeo",
    "Timothy Elliott",
    "Nobuyoshi Nakada",
  ]

  spec.email = "nokogiri-talk@googlegroups.com"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"

  spec.homepage = "https://github.com/paracycle/nokogiri"
  spec.metadata = {
    "source_code_uri" => "https://github.com/paracycle/nokogiri",
    "documentation_uri" => "https://nokogiri.org/rdoc/index.html",
    "changelog_uri" => "https://nokogiri.org/CHANGELOG.html",
  }

  spec.files = [
    "Gemfile",
    "LICENSE.md",
    "README.md",
    "bin/nokogiri",
    "doc/keyword_arguments.md",
  ] + Dir.glob("lib/**/*.rb").sort

  spec.bindir = "bin"
  spec.executables = ["nokogiri"]

  spec.extra_rdoc_files = ["README.md"]
  spec.rdoc_options = ["--main", "README.md"]
end
