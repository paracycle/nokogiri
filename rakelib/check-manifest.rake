# frozen_string_literal: true

# rubocop:disable Style/WordArray

desc "Perform a sanity check on the gemspec file list"
task :check_manifest, [:verbose] do |_, args|
  verbose = args[:verbose]

  raw_gemspec = Bundler.load_gemspec("nokogiri.gemspec")

  ignore_directories = %w{
    .bundle
    .DS_Store
    .git
    .github
    .ruby-lsp
    .vscode
    bench
    coverage
    gems
    html
    issues
    metrics
    misc
    pkg
    rakelib
    scripts
    sorbet
    test
    tmp
    vendor
    [0-9]*
  }
  ignore_files = %w[
    .editorconfig
    .gitignore
    .gitmodules
    .rubocop.yml
    .rubocop_exclude.yml
    .rubocop_todo.yml
    CHANGELOG.md
    CODE_OF_CONDUCT.md
    CONTRIBUTING.md
    Gemfile?*
    Rakefile
    SECURITY.md
    [a-z]*.{log,out}
    [0-9]*
    doc/examples/*
    doc/xml/*
    nokogiri.gemspec
  ]

  if verbose
    ignore_directories.each do |glob|
      matches = Dir.glob(glob).select { |filename| File.directory?(filename) }
      $stderr.puts "NOTE: ignored directory glob '#{glob}' has zero matches" if matches.empty?
    end

    ignore_files.each do |glob|
      matches = Dir.glob(glob).select { |filename| File.file?(filename) }
      $stderr.puts "NOTE: ignored file glob '#{glob}' has zero matches" if matches.empty?
    end
  end

  intended_directories = Dir.children(".")
    .select { |filename| File.directory?(filename) }
    .reject { |filename| ignore_directories.any? { |ig| File.fnmatch?(ig, filename) } }

  intended_files = Dir.children(".")
    .select { |filename| File.file?(filename) }
    .reject { |filename| ignore_files.any? { |ig| File.fnmatch?(ig, filename, File::FNM_EXTGLOB) } }

  intended_files += Dir.glob(intended_directories.map { |d| File.join(d, "/**/*") })
    .select { |filename| File.file?(filename) }
    .reject { |filename| ignore_files.any? { |ig| File.fnmatch?(ig, filename, File::FNM_EXTGLOB) } }
    .sort

  spec_files = raw_gemspec.files.sort

  missing_files = intended_files - spec_files
  extra_files = spec_files - intended_files

  unless missing_files.empty?
    puts "missing:"
    missing_files.sort.each { |f| puts "- #{f}" }
  end
  unless extra_files.empty?
    puts "unexpected:"
    extra_files.sort.each { |f| puts "+ #{f}" }
  end
end

# rubocop:enable Style/WordArray
