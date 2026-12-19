# frozen_string_literal: true

require "singleton"

module Nokogiri
  PACKAGED_LIBRARIES = false
  PRECOMPILED_LIBRARIES = false

  LIBXML_COMPILED_VERSION = "2.15.4"
  LIBXML_LOADED_VERSION = "21504"
  LIBXML_ICONV_ENABLED = true
  LIBXML_ZLIB_ENABLED = false
  LIBXML_HTTP_ENABLED = false
  LIBXML_MEMORY_MANAGEMENT = "ruby"
  LIBXML2_PATCHES = nil

  LIBXSLT_COMPILED_VERSION = "1.1.45"
  LIBXSLT_LOADED_VERSION = "10145"
  LIBXSLT_DATETIME_ENABLED = true
  LIBXSLT_PATCHES = nil

  module Test # :nodoc:
    def self.__foreign_error_handler(&block)
      raise LocalJumpError, "no block given" unless block

      nil
    end
  end

  class VersionInfo # :nodoc:
    include Singleton

    def jruby?
      false
    end

    def windows?
      ::RUBY_PLATFORM =~ /mingw|mswin/
    end

    def ruby_minor
      Gem::Version.new(::RUBY_VERSION).segments[0..1].join(".")
    end

    def engine
      defined?(::RUBY_ENGINE) ? ::RUBY_ENGINE : "mri"
    end

    def loaded_libxml_version
      Gem::Version.new(
        Nokogiri::LIBXML_LOADED_VERSION
          .scan(/^(\d+)(\d\d)(\d\d)(?!\d)/).first
          .collect(&:to_i)
          .join("."),
      )
    end

    def compiled_libxml_version
      Gem::Version.new(Nokogiri::LIBXML_COMPILED_VERSION)
    end

    def loaded_libxslt_version
      Gem::Version.new(
        Nokogiri::LIBXSLT_LOADED_VERSION
          .scan(/^(\d+)(\d\d)(\d\d)(?!\d)/).first
          .collect(&:to_i)
          .join("."),
      )
    end

    def compiled_libxslt_version
      Gem::Version.new(Nokogiri::LIBXSLT_COMPILED_VERSION)
    end

    def libxml2?
      defined?(Nokogiri::LIBXML_COMPILED_VERSION) ? true : false
    end

    def libxml2_has_iconv?
      defined?(Nokogiri::LIBXML_ICONV_ENABLED) && Nokogiri::LIBXML_ICONV_ENABLED
    end

    def libxml2_has_zlib?
      defined?(Nokogiri::LIBXML_ZLIB_ENABLED) && Nokogiri::LIBXML_ZLIB_ENABLED
    end

    def libxml2_has_http?
      defined?(Nokogiri::LIBXML_HTTP_ENABLED) && Nokogiri::LIBXML_HTTP_ENABLED
    end

    def libxslt_has_datetime?
      defined?(Nokogiri::LIBXSLT_DATETIME_ENABLED) && Nokogiri::LIBXSLT_DATETIME_ENABLED
    end

    def libxml2_using_packaged?
      libxml2? && Nokogiri::PACKAGED_LIBRARIES
    end

    def libxml2_using_system?
      libxml2? && !libxml2_using_packaged?
    end

    def libxml2_precompiled?
      libxml2_using_packaged? && Nokogiri::PRECOMPILED_LIBRARIES
    end

    def pure_ruby?
      true
    end

    def warnings
      warnings = []

      if libxml2?
        if compiled_libxml_version != loaded_libxml_version
          warnings << "Nokogiri was built against libxml version #{compiled_libxml_version}, but has dynamically loaded #{loaded_libxml_version}"
        end

        if compiled_libxslt_version != loaded_libxslt_version
          warnings << "Nokogiri was built against libxslt version #{compiled_libxslt_version}, but has dynamically loaded #{loaded_libxslt_version}"
        end
      end

      warnings
    end

    def to_hash
      vi = {
        "warnings" => warnings,
        "nokogiri" => {
          "version" => Nokogiri::VERSION,
          "pure_ruby" => true,
          "cppflags" => [],
          "ldflags" => [],
        },
        "ruby" => {
          "version" => ::RUBY_VERSION,
          "platform" => ::RUBY_PLATFORM,
          "gem_platform" => ::Gem::Platform.local.to_s,
          "description" => ::RUBY_DESCRIPTION,
          "engine" => engine,
        },
        "pure_ruby" => {
          "implementation" => "nokogiri-pure",
          "c_extensions" => false,
        },
      }

      if libxml2?
        libxml = {}
        if libxml2_using_packaged?
          libxml["source"] = "packaged"
          libxml["precompiled"] = libxml2_precompiled?
          libxml["patches"] = Nokogiri::LIBXML2_PATCHES
        else
          libxml["source"] = "system"
        end
        libxml["memory_management"] = Nokogiri::LIBXML_MEMORY_MANAGEMENT
        libxml["iconv_enabled"] = libxml2_has_iconv?
        libxml["zlib_enabled"] = libxml2_has_zlib?
        libxml["http_enabled"] = libxml2_has_http?
        libxml["compiled"] = compiled_libxml_version.to_s
        libxml["loaded"] = loaded_libxml_version.to_s
        vi["libxml"] = libxml

        libxslt = {}
        if libxml2_using_packaged?
          libxslt["source"] = "packaged"
          libxslt["precompiled"] = libxml2_precompiled?
          libxslt["patches"] = Nokogiri::LIBXSLT_PATCHES
        else
          libxslt["source"] = "system"
        end
        libxslt["datetime_enabled"] = libxslt_has_datetime?
        libxslt["compiled"] = compiled_libxslt_version.to_s
        libxslt["loaded"] = loaded_libxslt_version.to_s
        vi["libxslt"] = libxslt
      end

      vi
    end

    def to_markdown
      require "yaml"
      "# Nokogiri (#{Nokogiri::VERSION})\n" +
        YAML.dump(to_hash).each_line.map { |line| "    #{line}" }.join
    end
  end

  LOADED_LIBXML_SEGMENTS = LIBXML_LOADED_VERSION
    .scan(/^(\d+)(\d\d)(\d\d)(?!\d)/).first
    .map(&:to_i)
    .freeze
  private_constant :LOADED_LIBXML_SEGMENTS

  def self.uses_libxml?(requirement = nil)
    return false unless VersionInfo.instance.libxml2?
    return true unless requirement

    Gem::Requirement.new(requirement).satisfied_by?(VersionInfo.instance.loaded_libxml_version)
  rescue Ractor::IsolationError
    _ractor_safe_version_requirement?(requirement)
  end

  def self._ractor_safe_version_requirement?(requirement)
    reqs = case requirement
    when Array then requirement
    else [requirement]
    end
    loaded = LOADED_LIBXML_SEGMENTS
    reqs.all? do |r|
      r.to_s.split(",").all? do |part|
        m = /\A\s*(=|==|!=|>=|<=|>|<|~>)?\s*(\d+(?:\.\d+)*)\s*\z/.match(part)
        raise ArgumentError, "Illformed requirement [#{part.inspect}]" unless m

        op = m[1] || "="
        target = m[2].split(".").map(&:to_i)
        max_len = loaded.length > target.length ? loaded.length : target.length
        cmp = 0
        i = 0
        while i < max_len
          a = loaded[i] || 0
          b = target[i] || 0
          if a != b
            cmp = a <=> b
            break
          end
          i += 1
        end

        case op
        when "=", "==" then cmp == 0
        when "!="      then cmp != 0
        when ">"       then cmp > 0
        when ">="      then cmp >= 0
        when "<"       then cmp < 0
        when "<="      then cmp <= 0
        when "~>"
          if cmp < 0
            false
          else
            upper = target.length > 1 ? target[0...-1] : [target[0]]
            upper = upper.dup
            upper[-1] += 1
            ucmp = 0
            j = 0
            ulen = loaded.length > upper.length ? loaded.length : upper.length
            while j < ulen
              a = loaded[j] || 0
              b = upper[j] || 0
              if a != b
                ucmp = a <=> b
                break
              end
              j += 1
            end
            ucmp < 0
          end
        end
      end
    end
  end
  private_class_method :_ractor_safe_version_requirement?

  def self.uses_gumbo?
    uses_libxml?
  end

  def self.jruby?
    false
  end

  def self.pure_ruby?
    true
  end

  def self.libxml2_patches
    if VersionInfo.instance.libxml2_using_packaged?
      Nokogiri::VERSION_INFO["libxml"]["patches"]
    else
      []
    end
  end

  VERSION_INFO = VersionInfo.instance.to_hash
  defined?(Ractor) ? Ractor.make_shareable(VERSION_INFO) : VERSION_INFO.freeze
  VersionInfo.instance.freeze
end
