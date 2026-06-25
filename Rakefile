require "bundler/gem_tasks"
require "rake/testtask"

if RUBY_ENGINE == "jruby"
  # JRuby cannot build the C extension. Compile the Java extension
  # (ext/debug/java) into lib/debug/debug.jar instead.
  require "shellwords"

  JAVA_SOURCES = FileList["ext/debug/java/**/*.java"]
  JRUBY_JAR = File.join(RbConfig::CONFIG["prefix"], "lib", "jruby.jar")
  DEBUG_JAR = "lib/debug/debug.jar"

  desc "Compile the JRuby (Java) extension into #{DEBUG_JAR}"
  task :compile do
    classes = "tmp/java_classes"
    rm_rf classes
    mkdir_p classes
    sh "javac", "-cp", JRUBY_JAR, "-d", classes, *JAVA_SOURCES
    sh "jar", "cf", DEBUG_JAR, "-C", classes, "."
    puts "#{DEBUG_JAR} built."
  end

  require_relative "lib/debug/jruby/agent_builder"
  AGENT_LIB = "tmp/libdebug_jvmti.#{DEBUGGER__::JVMTI::AgentBuilder.ext}"
  # Platform-named binary shipped in the gem (lib/debug/libdebug_jvmti-<arch>-<os>.<ext>).
  PACKAGED_AGENT = "lib/debug/#{DEBUGGER__::JVMTI::AgentBuilder.platform_libname}"

  desc "Compile the native JVMTI agent (#{AGENT_LIB}); needs a C++ compiler + JDK headers"
  task :compile_agent do
    if DEBUGGER__::JVMTI::AgentBuilder.build(AGENT_LIB)
      puts "#{AGENT_LIB} built."
    else
      warn "Could not build the JVMTI agent (need a C++ compiler and a JDK with " \
           "jvmti.h; set JAVA_HOME to a JDK). Skipping."
    end
  end

  desc "Build the platform-specific agent into #{PACKAGED_AGENT} for packaging (CI release matrix)"
  task :package_agent do
    if DEBUGGER__::JVMTI::AgentBuilder.build(PACKAGED_AGENT)
      puts "#{PACKAGED_AGENT} built."
    else
      abort "Could not build the JVMTI agent for packaging (need a C++ compiler " \
            "and a JDK with jvmti.h; set JAVA_HOME to a JDK)."
    end
  end

  desc "Remove the built Java extension"
  task :clobber do
    rm_f DEBUG_JAR
    rm_f AGENT_LIB
    rm_f FileList["lib/debug/libdebug_jvmti-*.dylib", "lib/debug/libdebug_jvmti-*.so"]
    rm_rf "tmp/java_classes"
  end

  task :build => :compile
else
  begin
    require "rake/extensiontask"
    task :build => :compile

    Rake::ExtensionTask.new("debug") do |ext|
      ext.lib_dir = "lib/debug"
    end
  rescue LoadError
  end
end

task :default => [:clobber, :compile, 'README.md', :check_readme, :test_console]

file 'README.md' => ['lib/debug/session.rb', 'lib/debug/config.rb',
                     'exe/rdbg', 'misc/README.md.erb'] do
  require_relative 'lib/debug/session'
  require 'erb'
  File.write 'README.md', ERB.new(File.read('misc/README.md.erb')).result
  puts 'README.md is updated.'
end

task :check_readme do
  require_relative 'lib/debug/session'
  require 'erb'
  current_readme = File.read("README.md")
  generated_readme = ERB.new(File.read('misc/README.md.erb')).result

  if current_readme != generated_readme
    fail <<~MSG
      The content of README.md doesn't match its template and/or source.
      Please apply the changes to info source (e.g. command comments) or the template and run 'rake README.md' to update README.md.
    MSG
  end
end

desc "Run debug.gem test-framework tests"
Rake::TestTask.new(:test_test) do |t|
  t.test_files = FileList["test/support/*_test.rb"]
end

desc "Run all debugger console related tests"
Rake::TestTask.new(:test_console) do |t|
  t.test_files = FileList["test/console/*_test.rb"]
end

desc "Run all debugger protocols (CAP & DAP) related tests"
Rake::TestTask.new(:test_protocol) do |t|
  t.test_files = FileList["test/protocol/*_test.rb"]
end

desc "Run JRuby backend tests (no-op / omitted on other engines)"
Rake::TestTask.new(:test_jruby) do |t|
  t.test_files = FileList["test/jruby/*_test.rb"]
end

task test: 'test_console' do
  warn '`rake test` doesn\'t run protocol tests. Use `rake test_all` to test all.'
end

task test_all: [:test_test, :test_console, :test_protocol]
