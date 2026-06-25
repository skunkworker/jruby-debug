require_relative 'lib/debug/version'

Gem::Specification.new do |spec|
  spec.name          = "debug"
  spec.version       = DEBUGGER__::VERSION
  spec.authors       = ["Koichi Sasada"]
  spec.email         = ["ko1@atdot.net"]

  spec.summary       = %q{Debugging functionality for Ruby}
  spec.description   = %q{Debugging functionality for Ruby. This is completely rewritten debug.rb which was contained by the ancient Ruby versions.}
  spec.homepage      = "https://github.com/ruby/debug"
  spec.licenses      = ["Ruby", "BSD-2-Clause"]
  spec.required_ruby_version = Gem::Requirement.new(">= 2.7.0")

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/releases/tag/v#{spec.version}"

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    `git ls-files -z`.split("\x0").reject do |f|
      (f == __FILE__) || f.match(%r{\A(?:(?:bin|test|spec|features)/|\.(?:git|travis|circleci)|appveyor)})
    end
  end
  spec.bindir        = "exe"
  spec.executables   = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  # On JRuby there is no C extension; ship the prebuilt Java extension (jar)
  # instead and build it with the `java`-platform gem. Set BUILD_JAVA_GEM to
  # produce the java-platform gem from any engine. The optional native JVMTI
  # agent ships as source (ext/debug/jvmti/) and is built on demand by
  # DEBUGGER__::JVMTI::AgentBuilder (see exe/rdbg / JRUBY.md). The release CI
  # matrix additionally drops prebuilt per-OS/arch agents
  # (lib/debug/libdebug_jvmti-<arch>-<os>.{dylib,so}) into the build tree; any
  # present are bundled so a toolchain-free `gem install` still gets the JVMTI
  # tier, with build-on-demand as the fallback for unshipped platforms.
  if RUBY_PLATFORM == 'java' || ENV['BUILD_JAVA_GEM']
    spec.platform   = 'java'
    spec.files     += ['lib/debug/debug.jar']
    spec.files     += Dir['lib/debug/libdebug_jvmti-*.dylib', 'lib/debug/libdebug_jvmti-*.so']
  else
    spec.extensions = ['ext/debug/extconf.rb']
  end

  spec.add_dependency "irb", "~> 1.10" # for irb:debug integration
  spec.add_dependency "reline", ">= 0.3.8"
end
