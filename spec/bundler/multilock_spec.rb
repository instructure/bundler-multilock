# frozen_string_literal: true

describe Bundler::Multilock do
  it "generates a default Gemfile.lock when loaded, but not configured" do
    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.2"
    RUBY
      invoke_bundler("install")
      output = invoke_bundler("info concurrent-ruby")

      expect(output).to include("1.2.2")
      expect(File.read("Gemfile.lock")).to include("1.2.2")
    end
  end

  it "disallows duplicate lockfiles" do
    with_gemfile(<<~RUBY) do
      lockfile()
      lockfile()
    RUBY
      expect { invoke_bundler("install") }.to raise_error(/is already defined/)
    end
  end

  it "disallows multiple active lockfiles" do
    with_gemfile(<<~RUBY) do
      lockfile(active: true)
      lockfile("Gemfile.full.lock", active: true)
    RUBY
      expect { invoke_bundler("install") }.to raise_error(/can be flagged as active/)
    end
  end

  it "allows defaulting to an alternate lockfile" do
    with_gemfile(<<~RUBY) do
      lockfile(active: false)
      lockfile("Gemfile.full.lock", active: true)
    RUBY
      invoke_bundler("install")
    end
  end

  it "disallows no lockfile set as active" do
    with_gemfile(<<~RUBY) do
      lockfile(active: false)
      lockfile("Gemfile.full.lock") {}
    RUBY
      expect { invoke_bundler("install") }.to raise_error(/No lockfiles marked as active/)
    end
  end

  it "validates parent lockfile exists" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", parent: "Gemfile.missing.lock")
    RUBY
      expect { invoke_bundler("install") }.to raise_error(/Parent lockfile .+missing\.lock is not defined/)
    end
  end

  it "allows externally defined parents if they exist" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", parent: Bundler.default_lockfile)
    RUBY
      invoke_bundler("install")
    end
  end

  it "generates custom lockfiles with varying versions" do
    with_gemfile(<<~RUBY) do
      lockfile do
        gem "concurrent-ruby", "1.1.10"
      end
      lockfile "Gemfile.new.lock" do
        gem "concurrent-ruby", "1.2.2"
      end
    RUBY
      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include("1.1.10")
      expect(File.read("Gemfile.lock")).not_to include("1.2.2")
      expect(File.read("Gemfile.new.lock")).not_to include("1.1.10")
      expect(File.read("Gemfile.new.lock")).to include("1.2.2")
    end
  end

  it "handle _only_ custom variations" do
    with_gemfile(<<~RUBY) do
      gem "rake", "13.0.6"

      lockfile "Gemfile.variation1.lock" do
        gem "concurrent-ruby", "1.1.10"
      end
      lockfile "Gemfile.variation2.lock" do
        gem "concurrent-ruby", "1.2.2"
      end
    RUBY
      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include("rake")
      expect(File.read("Gemfile.lock")).not_to include("concurrent-ruby")

      output = invoke_bundler("list")
      expect(output).to include("rake")
      expect(output).not_to include("concurrent-ruby")

      output = invoke_bundler("info rake")
      expect(output).to include("13.0.6")
      output = invoke_bundler("info concurrent-ruby", allow_failure: true)
      expect(output).not_to include("1.1.10")

      expect(File.read("Gemfile.variation1.lock")).to include("concurrent-ruby")
      expect(File.read("Gemfile.variation1.lock")).to include("rake")
      expect(File.read("Gemfile.variation1.lock")).to include("1.1.10")
      expect(File.read("Gemfile.variation1.lock")).not_to include("1.2.2")
      expect(File.read("Gemfile.variation2.lock")).to include("concurrent-ruby")
      expect(File.read("Gemfile.variation2.lock")).to include("rake")
      expect(File.read("Gemfile.variation2.lock")).not_to include("1.1.10")
      expect(File.read("Gemfile.variation2.lock")).to include("1.2.2")
    end
  end

  it "bundle info, bundle list respect active" do
    with_gemfile(<<~RUBY) do
      gem "rake", "13.0.6"

      lockfile "Gemfile.variation1.lock", active: true do
        gem "concurrent-ruby", "1.1.10"
      end
      lockfile "Gemfile.variation2.lock" do
        gem "concurrent-ruby", "1.2.2"
      end
    RUBY
      invoke_bundler("install")

      output = invoke_bundler("list")
      expect(output).to include("rake")
      expect(output).to include("concurrent-ruby")

      output = invoke_bundler("info rake")
      expect(output).to include("13.0.6")
      output = invoke_bundler("info concurrent-ruby")
      expect(output).to include("1.1.10")
    end
  end

  it "generates lockfiles with a subset of gems" do
    with_gemfile(<<~RUBY) do
      lockfile "Gemfile.full.lock" do
        gem "test_local", path: "test_local"
      end

      gem "concurrent-ruby", "1.2.2"
    RUBY
      create_local_gem("test_local")

      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).not_to include("test_local")
      expect(File.read("Gemfile.full.lock")).to include("test_local")

      expect(File.read("Gemfile.lock")).to include("concurrent-ruby")
      expect(File.read("Gemfile.full.lock")).to include("concurrent-ruby")
    end
  end

  it "fails if an additional lockfile contains an invalid gem" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.new.lock") {}

      gem "concurrent-ruby", ">= 1.2.2"
    RUBY
      invoke_bundler("install")

      replace_lockfile_pin("Gemfile.lock", "concurrent-ruby", "1.2.2")
      replace_lockfile_pin("Gemfile.new.lock", "concurrent-ruby", "1.2.2")
      invoke_bundler("install")

      replace_lockfile_pin("Gemfile.new.lock", "concurrent-ruby", "1.2.3")
      invoke_bundler("install", env: { "BUNDLE_LOCKFILE" => "Gemfile.new.lock" })

      expect { invoke_bundler("check") }.to raise_error(/concurrent-ruby.*does not match/m)
    end
  end

  it "preserves the locked version of a gem in an alternate lockfile when updating a different gem in common" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", active: true) do
        gem "net-smtp", "0.3.2"
      end

      gem "net-ldap", "0.17.0"
    RUBY
      invoke_bundler("install")

      expect(invoke_bundler("info net-ldap")).to include("0.17.0")
      expect(invoke_bundler("info net-smtp")).to include("0.3.2")

      # loosen the requirement on both gems
      write_gemfile(<<~RUBY)
        lockfile("Gemfile.full.lock", active: true) do
          gem "net-smtp", "~> 0.3"
        end

        gem "net-ldap", "~> 0.17"
      RUBY

      # but only update net-ldap
      invoke_bundler("update net-ldap")

      # net-smtp should be untouched, even though it's no longer pinned
      expect(invoke_bundler("info net-ldap")).not_to include("0.17.0")
      expect(invoke_bundler("info net-smtp")).to include("0.3.2")
    end
  end

  it "maintains consistency across multiple Gemfiles" do
    with_gemfile(<<~RUBY) do
      lockfile("local_test/Gemfile.lock",
               gemfile: "local_test/Gemfile")

      gem "net-smtp", "0.3.2"
    RUBY
      create_local_gem("local_test", <<~RUBY)
        spec.add_dependency "net-smtp", "~> 0.3"
      RUBY

      invoke_bundler("install")

      # locks to 0.3.2 in the local gem's lockfile, even though the local
      # gem itself would allow newer
      expect(File.read("local_test/Gemfile.lock")).to include("0.3.2")
    end
  end

  it "adds dependencies that only the parent lockfile's versions need when syncing an older version" do
    with_gemfile(<<~RUBY) do
      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")

      gem "activesupport", "7.0.8.7"
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "activesupport", ">= 6.1", "< 7.1"
      RUBY

      invoke_bundler("install")
      expect(File.read("other/Gemfile.lock")).to include("activesupport (7.0.8.7)")
      expect(File.read("other/Gemfile.lock")).not_to include("zeitwerk")

      # activesupport 6.1 depends on zeitwerk, but 7.0 doesn't
      write_gemfile(<<~RUBY)
        lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")

        gem "activesupport", "6.1.7.10"
      RUBY
      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include("activesupport (6.1.7.10)")
      expect(File.read("other/Gemfile.lock")).to include("activesupport (6.1.7.10)")
      expect(File.read("other/Gemfile.lock")).to include("zeitwerk")
      invoke_bundler("check")
    end
  end

  it "doesn't add plugins from the main Gemfile to the lockfiles of other Gemfiles" do
    with_gemfile(<<~RUBY) do
      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "rake", "13.2.1"
      RUBY

      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include("bundler-multilock")
      expect(File.read("other/Gemfile.lock")).not_to include("bundler-multilock")
      invoke_bundler("check")
    end
  end

  it "doesn't warn about plugins being listed twice when another Gemfile declares them too" do
    with_gemfile("") do
      create_local_gem("dummy-plugin", 'spec.files = ["plugins.rb"]')
      File.write("dummy-plugin/plugins.rb", "# does nothing\n")
      dummy_plugin = %(plugin "dummy-plugin", path: #{File.expand_path("dummy-plugin").inspect})
      write_gemfile(<<~RUBY)
        #{dummy_plugin}

        lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")
      RUBY
      FileUtils.mkdir_p("other")
      other_gemfile = <<~RUBY
        source "https://rubygems.org"

        plugin "bundler-multilock", "#{plugin_requirement}", path: #{plugin_path.inspect}
        #{dummy_plugin}
        return unless Plugin.loaded?("bundler-multilock")

        gem "rake", "13.2.1"
      RUBY
      File.write("other/Gemfile", other_gemfile)
      invoke_bundler("install")

      env = { "BUNDLE_LOCKFILE" => "other/Gemfile.lock" }
      expect(invoke_bundler("list", env:)).not_to include("more than once")
      expect(File.read("other/Gemfile.lock"))
        .to include("    bundler-multilock (#{Bundler::Multilock::VERSION})", "    dummy-plugin (0.0.1)")

      # it still warns if that Gemfile declares one of them a second time
      File.write("other/Gemfile", other_gemfile.sub(%(gem "rake"), %(#{dummy_plugin}\ngem "rake")))
      expect(invoke_bundler("list", env:)).to include("lists the gem dummy-plugin (>= 0) more than once")

      # and it still fails if the declarations don't match exactly
      File.write("other/Gemfile", other_gemfile.sub(dummy_plugin, dummy_plugin.sub("path:", %("= 0.0.1", path:))))
      expect { invoke_bundler("list", env:) }
        .to raise_error(/cannot specify the same gem twice with different version requirements/)
    end
  end

  it "syncs a plugin declared in both Gemfiles to the other Gemfile's lockfile" do
    with_gemfile(<<~RUBY) do
      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        plugin "bundler-multilock", "#{plugin_requirement}", path: #{plugin_path.inspect}
        return unless Plugin.loaded?("bundler-multilock")

        gem "rake", "13.2.1"
      RUBY
      invoke_bundler("install")
      expect(File.read("other/Gemfile.lock")).to include("    bundler-multilock (#{Bundler::Multilock::VERSION})")

      # as if the other Gemfile's lockfile was created before it declared the plugin
      lockfile = File.read("other/Gemfile.lock")
                     .sub(/^PATH\n  remote: [^\n]*\n  specs:\n    bundler-multilock .*?\n\n/m, "")
                     .gsub(/^  bundler-multilock .*\n/, "")
      File.write("other/Gemfile.lock", lockfile)
      expect(File.read("other/Gemfile.lock")).not_to include("bundler-multilock")
      # (removing the plugin also removed its source)
      expect { invoke_bundler("check") }
        .to raise_error(%r{The sources in other/Gemfile.lock do not match other/Gemfile.\n  Only in other/Gemfile: })

      invoke_bundler("install")
      expect(File.read("other/Gemfile.lock")).to include("    bundler-multilock (#{Bundler::Multilock::VERSION})")
      invoke_bundler("check")
    end
  end

  it "maintains consistency across local gem's lockfiless when one is included in the other" do
    with_gemfile(<<~RUBY) do
      lockfile("local_test/Gemfile.lock",
               gemfile: "local_test/Gemfile")

      gem "local_test", path: "local_test"
      gem "net-smtp", "0.3.2"
    RUBY
      create_local_gem("local_test", <<~RUBY)
        spec.add_dependency "net-smtp", "~> 0.3"
      RUBY

      invoke_bundler("install")

      replace_lockfile_pin("local_test/Gemfile.lock", "net-smtp", "0.3.3")

      # write_gemfile(<<~RUBY)
      #   lockfile("local_test/Gemfile.lock",
      #          gemfile: "local_test/Gemfile")

      #   gem "net-smtp", "~> 0.3.2"
      # RUBY

      invoke_bundler("install")
      expect(File.read("local_test/Gemfile.lock")).to include("0.3.2")
    end
  end

  it "syncs from a parent lockfile" do
    with_gemfile(<<~RUBY) do
      # activesupport 6.0 requires minitest 5
      gem "minitest", "~> 5.1"

      lockfile do
        gem "activesupport", "~> 6.1.0"
      end

      lockfile("Gemfile.6.0.lock") do
        gem "activesupport", "~> 6.0.0"
      end

      lockfile("Gemfile.6.0-alt.lock", parent: "Gemfile.6.0.lock") do
        gem "activesupport", "> 5.2", "< 7.2"
      end
    RUBY
      invoke_bundler("install")

      default = invoke_bundler("info activesupport")
      six_oh = invoke_bundler("info activesupport 2> /dev/null", env: { "BUNDLE_LOCKFILE" => "Gemfile.6.0.lock" })
      alt = invoke_bundler("info activesupport 2> /dev/null", env: { "BUNDLE_LOCKFILE" => "Gemfile.6.0-alt.lock" })

      expect(default).to include("6.1")
      expect(default).not_to eq six_oh
      expect(six_oh).to include("6.0")
      # alt is the same as 6.0, even though it should allow 6.1
      expect(alt).to eq six_oh
    end
  end

  it "whines about non-pinned dependencies in flagged gemfiles" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
        gem "net-smtp", "~> 0.3"
      end

      gem "net-ldap", "0.17.0"
    RUBY
      expect do
        invoke_bundler("install")
      end.to raise_error(/net-smtp \([0-9.]+\) in Gemfile.full.lock has not been pinned/m)

      # not only have to pin net-smtp, but also its transitive dependencies
      write_gemfile(<<~RUBY)
        lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
          gem "net-smtp", "0.3.2"
            gem "net-protocol", "0.2.1"
            gem "timeout", "0.3.2"
        end

        gem "net-ldap", "0.17.0"
      RUBY

      invoke_bundler("install") # no error, because it's now pinned
    end
  end

  it "installs a missing lockfile that enforces pinned dependencies when frozen" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
        gem "net-smtp", "0.3.2"
        gem "net-protocol", "0.2.1"
        gem "timeout", "0.3.2"
      end

      gem "net-ldap", "0.17.0"
    RUBY
      invoke_bundler("install")
      File.delete("Gemfile.full.lock")

      invoke_bundler("config set --local frozen true")
      invoke_bundler("install")

      expect(File.read("Gemfile.full.lock")).to include("net-smtp (0.3.2)")
    end
  end

  it "fails to install a missing lockfile that enforces pinned dependencies when frozen if they aren't pinned" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
        gem "net-smtp", "0.3.2"
        gem "net-protocol", "0.2.1"
        gem "timeout", "0.3.2"
      end

      gem "net-ldap", "0.17.0"
    RUBY
      invoke_bundler("install")
      File.delete("Gemfile.full.lock")

      write_gemfile(<<~RUBY)
        lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
          gem "net-smtp", "~> 0.3"
        end

        gem "net-ldap", "0.17.0"
      RUBY

      invoke_bundler("config set --local frozen true")
      expect do
        invoke_bundler("install")
      end.to raise_error(/net-smtp \([0-9.]+\) in Gemfile.full.lock has not been pinned/m)
      invoke_bundler("config set --local frozen false")
    end
  end

  it "keeps the parent's platforms when generating a missing lockfile requires resolving remotely" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
        gem "net-smtp", "0.3.2"
        gem "net-protocol", "0.2.1"
        gem "timeout", "0.3.2"
      end
    RUBY
      use_local_bundle_path
      invoke_bundler("install")
      parent_platforms = File.read("Gemfile.lock")[/PLATFORMS\n(?:  .*\n)+/]
      expect(parent_platforms).to include((RUBY_ENGINE == "jruby") ? "universal-java" : "ruby")

      # with the additional gems not available locally, it first tries to resolve locally, then falls back to remote
      File.delete("Gemfile.full.lock")
      uninstall_local_gem("net-smtp", "0.3.2")
      uninstall_local_gem("net-protocol", "0.2.1")
      uninstall_local_gem("timeout", "0.3.2")

      invoke_bundler("config set --local frozen true")
      invoke_bundler("install")
      invoke_bundler("config set --local frozen false")

      expect(File.read("Gemfile.full.lock")[/PLATFORMS\n(?:  .*\n)+/]).to eq(parent_platforms)
    end
  end

  it "reports what's wrong with an existing alternate lockfile when frozen, instead of trying to fix it" do
    with_gemfile(<<~RUBY) do
      gem "rake", "13.2.1"

      lockfile("Gemfile.alt.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      use_local_bundle_path
      invoke_bundler("install")
      uninstall_local_gem("concurrent-ruby", "1.2.1")

      lockfile = File.read("Gemfile.alt.lock")
      File.write("Gemfile.alt.lock", lockfile.sub(/BUNDLED WITH\n  .*\n/, "BUNDLED WITH\n  4.0.0\n"))

      invoke_bundler("config set --local frozen true")
      expect do
        invoke_bundler("install")
      end.to raise_error(/bundler \(4\.0\.0\) in Gemfile.alt.lock does not match the parent lockfile's version/) { |e|
        expect(e.message).not_to include("frozen mode is set")
      }
      invoke_bundler("config set --local frozen false")

      # and the gems it locks were still installed
      expect(Dir["#{local_gem_dir}/gems/concurrent-ruby-1.2.1"]).not_to be_empty
    end
  end

  context "with mismatched dependencies disallowed" do
    it "notifies about mismatched versions between different lockfiles" do
      with_gemfile(<<~RUBY) do
        lockfile do
          gem "activesupport", ">= 6.0", "< 7.0"
        end

        lockfile("Gemfile.full.lock") do
          gem "activesupport", "6.0.6.1"
        end
      RUBY
        expect do
          invoke_bundler("install")
        end.to raise_error(Regexp.new("activesupport \\(6.0.6.1\\) in Gemfile.full.lock " \
                                      "does not match the parent lockfile's version"))
      end
    end

    it "notifies about mismatched versions between different lockfiles for sub-dependencies" do
      with_gemfile(<<~RUBY) do
        gem "activesupport", "6.1.7.6" # depends on tzinfo ~> 2.0, so will get >= 2.0.6

        lockfile("Gemfile.full.lock") do
          gem "tzinfo", "2.0.5"
        end

      RUBY
        expect do
          invoke_bundler("install")
        end.to raise_error(/tzinfo \(2.0.5\) in Gemfile.full.lock does not match the parent lockfile's version/)
      end
    end
  end

  it "allows mismatched explicit dependencies by default" do
    with_gemfile(<<~RUBY) do
      lockfile do
        gem "activesupport", "~> 6.0.0"
      end

      lockfile("Gemfile.new.lock") do
        gem "activesupport", "6.1.7.6"
      end
    RUBY
      invoke_bundler("install") # no error
      expect(File.read("Gemfile.lock")).to include("6.0.")
      expect(File.read("Gemfile.lock")).not_to include("6.1.7.6")
      expect(File.read("Gemfile.new.lock")).not_to include("6.0.")
      expect(File.read("Gemfile.new.lock")).to include("6.1.7.6")
    end
  end

  it "disallows mismatched implicit dependencies" do
    with_gemfile(<<~RUBY) do
      lockfile("local_test/Gemfile.lock",
               gemfile: "local_test/Gemfile")

      gem "snaky_hash", "2.0.1"
    RUBY
      create_local_gem("local_test", <<~RUBY)
        spec.add_dependency "zendesk_api", "1.28.0"
      RUBY

      expect do
        invoke_bundler("install")
      end.to raise_error(Regexp.new("hashie \\(4[0-9.]+\\) in local_test/Gemfile.lock " \
                                    "does not match the parent lockfile's version \\(@([0-9.]+)\\)"))
    end
  end

  it "removes transitive deps from secondary lockfiles when they disappear from the primary lockfile" do
    with_gemfile(<<~RUBY) do
      lockfile("Gemfile.full.lock") {}

      gem "pact-mock_service", "3.11.0"
    RUBY
      # get 3.11.0 intalled
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        lockfile("Gemfile.full.lock") {}

        gem "pact-mock_service", "~> 3.11.0"
      RUBY

      # update the lockfiles with the looser dependency (but with 3.11.0)
      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include("filelock")
      full_lock = File.read("Gemfile.full.lock")
      expect(full_lock).to include("filelock")

      # update the default lockfile to 3.11.2
      invoke_bundler("update")

      # but revert the full lockfile, and re-sync it
      # as part of a regular bundle install
      File.write("Gemfile.full.lock", full_lock)

      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).not_to include("filelock")
      expect(File.read("Gemfile.full.lock")).not_to include("filelock")
    end
  end

  it "updates the lockfile when restrictions are loosened (in the alternate lockfile)" do
    skip "JRuby can't remove the ruby platform" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.full.lock", active: true) do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        lockfile("Gemfile.full.lock", active: true) do
          gem "concurrent-ruby", "~> 1.2.0"
        end
      RUBY

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to include("~> 1.2.0")
    end
  end

  it "updates the lockfile when restrictions are loosened" do
    skip "JRuby can't remove the ruby platform" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.1"

      lockfile("Gemfile.full.lock", active: true) do
      end
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "concurrent-ruby", "~> 1.2.0"

        lockfile("Gemfile.full.lock", active: true) do
        end
      RUBY

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to include("~> 1.2.0")
    end
  end

  it "updates the lockfile when a gem updates, and the alternate lockfile " \
     "has the exact same set of gems as the default lockfile" do
    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.1"

      lockfile("Gemfile.full.lock", active: true) do
      end
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "concurrent-ruby", "~> 1.2.0"

        lockfile("Gemfile.full.lock", active: true) do
        end
      RUBY

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to include("1.2.1")

      replace_lockfile_pin("Gemfile.lock", "concurrent-ruby", "1.2.2")

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to include("1.2.2")
    end
  end

  it "updates the lockfile when only the platforms differ" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.full.lock") {}
    RUBY
      invoke_bundler("install")

      # (a platform that isn't the current one, which can't be removed)
      invoke_bundler("lock --add-platform x64-mingw-ucrt")

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to include("x64-mingw-ucrt")

      invoke_bundler("lock --remove-platform x64-mingw-ucrt")

      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).not_to include("x64-mingw-ucrt")
    end
  end

  it "keeps the parent's platforms when only a platform specific variant of a gem is installed locally" do
    with_gemfile(<<~RUBY) do
      gem "nokogiri"

      lockfile("Gemfile.full.lock") do
        gem "rake", "13.2.1"
      end
    RUBY
      use_local_bundle_path
      invoke_bundler("install")
      platforms = File.read("Gemfile.lock")[/PLATFORMS\n(?:  .*\n)+/]
      expect(platforms).to include((RUBY_ENGINE == "jruby") ? "universal-java" : "ruby")

      # everything is installed now, so the alternate lockfile is generated by resolving locally,
      # where only the platform specific variant of nokogiri (and not what its source variant needs)
      # can be seen
      Dir["#{local_gem_dir}/{gems,specifications,cache}/mini_portile2-*"].each { |path| FileUtils.rm_rf(path) }
      Dir["#{local_gem_dir}/{gems,specifications,cache}/nokogiri-*"].each do |path|
        FileUtils.rm_rf(path) unless File.basename(path).match?(/nokogiri-[\d.]+-[a-z]/)
      end
      File.delete("Gemfile.full.lock")
      invoke_bundler("install")

      expect(File.read("Gemfile.full.lock")[/PLATFORMS\n(?:  .*\n)+/]).to eq(platforms)
    end
  end

  it "removes source variants from the alternate lockfile when removing the ruby platform" do
    skip "JRuby can't remove the ruby platform" if RUBY_ENGINE == "jruby"
    with_gemfile(<<~RUBY) do
      gem "nokogiri"

      lockfile("Gemfile.full.lock") do
        gem "rake"
      end
    RUBY
      invoke_bundler("install")
      expect(File.read("Gemfile.full.lock")).to match(/^    mini_portile2 /)
      expect(File.read("Gemfile.full.lock")).to match(/^    nokogiri \(\d[\d.]*\)$/)

      invoke_bundler("lock --remove-platform ruby")

      [File.read("Gemfile.lock"), File.read("Gemfile.full.lock")].each do |lockfile|
        expect(lockfile).not_to match(/^    mini_portile2 /)
        expect(lockfile).not_to match(/^    nokogiri \(\d[\d.]*\)$/)
      end
      invoke_bundler("check")
    end
  end

  # (like when the parent had a platform removed or added, but the alternate lockfile didn't,
  # or got its gems back, while its platforms still match the parent's)
  {
    "ruby" => /^    nokogiri \(\d[\d.]*\)$/,
    "x86_64-linux-musl" => /^    nokogiri \(\d[\d.]*-x86_64-linux-musl\)$/
  }.each do |platform, variant|
    context "when the alternate lockfile and the parent lockfile disagree on the gems for #{platform}" do
      before do
        skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"
      end

      # @return [String] the lockfile, listing a platform that it doesn't have any gems for
      def listing_platform(lockfile, platform)
        lockfile.sub(/^PLATFORMS$/, <<~TEXT.chomp)
          PLATFORMS
            #{platform}
        TEXT
      end

      def with_variants_of(platform, variant)
        with_gemfile(<<~RUBY) do
          gem "nokogiri"

          lockfile("Gemfile.full.lock", enforce_pinned_additional_dependencies: true) do
            gem "rake", "13.2.1"
          end
        RUBY
          invoke_bundler("install")
          with_platform = File.read("Gemfile.full.lock")
          expect(with_platform).to match(variant)
          platforms = ->(file) { File.read(file)[/PLATFORMS\n(?:  .*\n)+/] }

          invoke_bundler("lock --remove-platform #{platform}")
          expect(File.read("Gemfile.lock")).not_to match(variant)
          without_platform = File.read("Gemfile.full.lock")

          yield with_platform, without_platform, platforms
        end
      end

      if platform == "ruby"
        # Bundler keeps (and adds) the source variants of gems, whether or not the ruby platform is listed
        it "tolerates source variants of the same gem versions that the parent doesn't have" do
          with_variants_of(platform, variant) do |with_platform, _without_platform, platforms|
            File.write("Gemfile.full.lock", with_platform.sub("  #{platform}\n", ""))
            original = File.read("Gemfile.full.lock")
            expect(original).to match(variant)
            expect(platforms.call("Gemfile.full.lock")).to eq(platforms.call("Gemfile.lock"))

            # not even that they (and mini_portile2, which only they need) aren't in the parent lockfile
            # when it enforces pinned dependencies
            expect(invoke_bundler("install")).not_to match(/has not been pinned|gem variants/)
            invoke_bundler("check")
            expect(File.read("Gemfile.full.lock")).to eq(original)

            invoke_bundler("config set --local frozen true")
            invoke_bundler("install")
            invoke_bundler("config set --local frozen false")
            expect(File.read("Gemfile.full.lock")).to eq(original)
          end
        end
      else
        it "removes the gems the parent doesn't have when syncing" do
          with_variants_of(platform, variant) do |with_platform, _without_platform, platforms|
            # put the gems back in the alternate lockfile, leaving its platforms alone
            File.write("Gemfile.full.lock", with_platform.sub("  #{platform}\n", ""))
            expect(File.read("Gemfile.full.lock")).to match(variant)
            expect(platforms.call("Gemfile.full.lock")).to eq(platforms.call("Gemfile.lock"))

            invoke_bundler("install")

            expect(File.read("Gemfile.full.lock")).not_to match(variant)
            expect(platforms.call("Gemfile.full.lock")).to eq(platforms.call("Gemfile.lock"))
            invoke_bundler("check")
          end
        end

        it "doesn't change the lockfile when frozen, and says what's wrong with it" do
          with_variants_of(platform, variant) do |with_platform, _without_platform, _platforms|
            File.write("Gemfile.full.lock", with_platform.sub("  #{platform}\n", ""))
            original = File.read("Gemfile.full.lock")

            invoke_bundler("config set --local frozen true")
            expect { invoke_bundler("install") }.to raise_error do |error|
              expect(error.message).to include("Gemfile.full.lock has gem variants that Gemfile.lock doesn't")
              expect(error.message).to include("nokogiri (1.")
              expect(error.message).to include("can't be fixed while the bundle is frozen")
              expect(error.message).not_to include("has not been pinned")
            end
            invoke_bundler("config set --local frozen false")

            expect(File.read("Gemfile.full.lock")).to eq(original)
          end
        end
      end

      it "adds the gems the parent has when syncing" do
        with_variants_of(platform, variant) do |_with_platform, without_platform, platforms|
          # the parent gets the platform back, but the alternate lockfile only lists it
          invoke_bundler("lock --add-platform #{platform}")
          expect(File.read("Gemfile.lock")).to match(variant)
          File.write("Gemfile.full.lock", listing_platform(without_platform, platform))
          expect(File.read("Gemfile.full.lock")).not_to match(variant)

          invoke_bundler("install")

          expect(File.read("Gemfile.full.lock")).to match(variant)
          expect(platforms.call("Gemfile.full.lock").lines.sort).to eq(platforms.call("Gemfile.lock").lines.sort)
          invoke_bundler("check")
        end
      end

      it "says the gems are missing when frozen" do
        with_variants_of(platform, variant) do |_with_platform, without_platform, _platforms|
          invoke_bundler("lock --add-platform #{platform}")
          File.write("Gemfile.full.lock", listing_platform(without_platform, platform))
          original = File.read("Gemfile.full.lock")

          invoke_bundler("config set --local frozen true")
          expect { invoke_bundler("install") }.to raise_error do |error|
            expect(error.message).to include("Gemfile.full.lock is missing gem variants that Gemfile.lock has")
            expect(error.message).to include("can't be fixed while the bundle is frozen")
          end
          invoke_bundler("config set --local frozen false")

          expect(File.read("Gemfile.full.lock")).to eq(original)
        end
      end
    end
  end

  it "allows an alternate Gemfile to only have source variants of a gem with force_ruby_platform" do
    skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")

      gem "nokogiri"
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "nokogiri", force_ruby_platform: true
      RUBY

      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to match(/^    nokogiri \(\d[\d.]*-[a-z]/)
      other = File.read("other/Gemfile.lock")
      expect(other).to match(/^    nokogiri \(\d[\d.]*\)$/)
      expect(other).not_to match(/^    nokogiri \(\d[\d.]*-[a-z]/)

      # it's not out of sync, so there's nothing to sync, even when frozen
      expect(invoke_bundler("install")).not_to include("gem variants")
      invoke_bundler("check")
      invoke_bundler("config set --local frozen true")
      invoke_bundler("install")
      invoke_bundler("config set --local frozen false")
    end
  end

  it "removes a platform the parent omitted, even when the parent keeps a source variant of a gem" do
    skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      gem "nokogiri"

      lockfile("Gemfile.full.lock") do
        gem "rake", "13.2.1"
      end
    RUBY
      invoke_bundler("install")
      platforms = ->(file) { File.read(file)[/PLATFORMS\n(?:  .*\n)+/] }
      expect(platforms.call("Gemfile.lock")).to include("  ruby\n")

      # the parent omits ruby, but (like Bundler does) still has the source variant of nokogiri, while the
      # alternate lockfile still lists ruby, but only has the native variants
      File.write("Gemfile.lock", File.read("Gemfile.lock").sub("  ruby\n", ""))
      File.write("Gemfile.full.lock",
                 File.read("Gemfile.full.lock")
                     .sub(/^    nokogiri \(\d[\d.]*\)\n(?:      .*\n)+/, "")
                     .sub(/^    mini_portile2 \(.*\)\n/, ""))
      expect(File.read("Gemfile.lock")).to match(/^    nokogiri \(\d[\d.]*\)$/)
      expect(File.read("Gemfile.full.lock")).not_to match(/^    nokogiri \(\d[\d.]*\)$/)

      invoke_bundler("install")

      expect(platforms.call("Gemfile.full.lock")).to eq(platforms.call("Gemfile.lock"))
      invoke_bundler("check")
    end
  end

  it "doesn't exempt a source variant from another source from pin enforcement" do
    skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      gem "sorbet-static"

      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile", enforce_pinned_additional_dependencies: true)
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "sorbet-static"
      RUBY
      invoke_bundler("install")
      version = File.read("Gemfile.lock")[/^    sorbet-static \((\d[\d.]*)-/, 1]
      # sorbet-static only has platform specific variants, so the parent lockfile doesn't have a source variant
      expect(version).not_to be_nil
      expect(File.read("Gemfile.lock")).not_to match(/^    sorbet-static \(#{Regexp.escape(version)}\)$/)

      # a fork of it with the same version, from git, that isn't pinned to a revision
      FileUtils.mkdir_p("fork")
      File.write("fork/sorbet-static.gemspec", <<~RUBY)
        Gem::Specification.new do |spec|
          spec.name    = "sorbet-static"
          spec.version = #{version.inspect}
          spec.authors = ["Instructure"]
          spec.summary = "for testing only"
        end
      RUBY
      Dir.chdir("fork") do
        system("git init -q . && git add . && git -c user.name=test -c user.email=test@example.com commit -q -m init")
      end
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "sorbet-static", git: #{File.join(Dir.pwd, "fork").inspect}, force_ruby_platform: true
      RUBY
      File.delete("other/Gemfile.lock")

      expect { invoke_bundler("install") }
        .to raise_error(/sorbet-static \(#{Regexp.escape(version)}\) .*has not been pinned/)
    end
  end

  it "allows an alternate Gemfile to restrict the platforms of a shared gem" do
    skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      lockfile("other/Gemfile.lock", gemfile: "other/Gemfile")

      gem "nokogiri"
    RUBY
      FileUtils.mkdir_p("other")
      File.write("other/Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "nokogiri", platforms: :ruby
      RUBY
      invoke_bundler("install")

      # the parent lockfile gets a variant for Windows, which the alternate lockfile intentionally doesn't need
      invoke_bundler("lock --add-platform x64-mingw-ucrt")
      expect(File.read("Gemfile.lock")).to match(/^    nokogiri \(\d[\d.]*-x64-mingw-ucrt\)$/)
      expect(File.read("other/Gemfile.lock")).to include("  x64-mingw-ucrt\n")
      expect(File.read("other/Gemfile.lock")).not_to match(/^    nokogiri \(\d[\d.]*-x64-mingw-ucrt\)$/)

      expect(invoke_bundler("install")).not_to include("gem variants")
      invoke_bundler("check")
      invoke_bundler("config set --local frozen true")
      invoke_bundler("install")
      invoke_bundler("config set --local frozen false")
    end
  end

  context "when the alternate lockfile lost every native variant of a gem, without force_ruby_platform" do
    before do
      skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"
    end

    def with_lost_native_variants
      with_gemfile(<<~RUBY) do
        gem "nokogiri"

        lockfile("Gemfile.full.lock") do
          gem "rake", "13.2.1"
        end
      RUBY
        invoke_bundler("install")
        native = /^    nokogiri \(\d[\d.]*-[a-z][^)]*\)\n(?:      .*\n)+/
        expect(File.read("Gemfile.full.lock")).to match(native)

        # (the source variant, and what it needs, is still there, and all the platforms are still listed)
        File.write("Gemfile.full.lock", File.read("Gemfile.full.lock").gsub(native, ""))
        expect(File.read("Gemfile.full.lock")).not_to match(/^    nokogiri \(\d[\d.]*-[a-z]/)
        expect(File.read("Gemfile.full.lock")).to match(/^    nokogiri \(\d[\d.]*\)$/)

        yield
      end
    end

    it "adds them back when syncing" do
      with_lost_native_variants do
        invoke_bundler("install")

        expect(File.read("Gemfile.full.lock")).to match(/^    nokogiri \(\d[\d.]*-[a-z]/)
        invoke_bundler("check")
      end
    end

    it "doesn't change the lockfile when frozen, and says what's wrong with it" do
      with_lost_native_variants do
        original = File.read("Gemfile.full.lock")

        invoke_bundler("config set --local frozen true")
        expect { invoke_bundler("install") }.to raise_error do |error|
          expect(error.message).to include("Gemfile.full.lock is missing gem variants that Gemfile.lock has")
          expect(error.message).to include("nokogiri (1.")
          expect(error.message).to include("can't be fixed while the bundle is frozen")
        end
        invoke_bundler("config set --local frozen false")

        expect(File.read("Gemfile.full.lock")).to eq(original)
      end
    end
  end

  context "when the alternate lockfile has an older version of a gem left behind next to ones the parent has" do
    before do
      skip "JRuby only locks java gems, so there are no variants for other platforms" if RUBY_ENGINE == "jruby"
    end

    def with_left_behind_variants
      with_gemfile(<<~RUBY) do
        gem "nokogiri"

        lockfile("Gemfile.full.lock") do
          gem "rake", "13.2.1"
        end
      RUBY
        invoke_bundler("install")
        invoke_bundler("lock --remove-platform ruby")

        # an older source variant, and what it needs, from a merge, next to the current native variants
        older_variant = <<~TEXT.gsub(/^/, "    ")
          nokogiri (1.18.10)
            mini_portile2 (~> 2.8.2)
            racc (~> 1.4)
        TEXT
        older_dependency = <<~TEXT.gsub(/^/, "    ")
          mini_portile2 (2.8.9)
        TEXT
        left_behind = File.read("Gemfile.full.lock")
                          .sub(/^    nokogiri \(/) { "#{older_variant}    nokogiri (" }
                          .sub(/^    racc \(/) { "#{older_dependency}    racc (" }
        File.write("Gemfile.full.lock", left_behind)
        expect(File.read("Gemfile.full.lock")).to include("nokogiri (1.18.10)")

        yield
      end
    end

    it "removes it when syncing" do
      with_left_behind_variants do
        invoke_bundler("install")

        expect(File.read("Gemfile.full.lock")).not_to include("nokogiri (1.18.10)")
        expect(File.read("Gemfile.full.lock")).not_to include("mini_portile2")
        invoke_bundler("check")
      end
    end

    it "doesn't change the lockfile when frozen, and says what's wrong with it" do
      with_left_behind_variants do
        original = File.read("Gemfile.full.lock")

        invoke_bundler("config set --local frozen true")
        expect { invoke_bundler("install") }.to raise_error do |error|
          expect(error.message).to include("Gemfile.full.lock has gem variants that Gemfile.lock doesn't")
          expect(error.message).to include("nokogiri (1.18.10)")
          expect(error.message).to include("can't be fixed while the bundle is frozen")
        end
        invoke_bundler("config set --local frozen false")

        expect(File.read("Gemfile.full.lock")).to eq(original)
      end
    end
  end

  it "adds the gems for a platform to the alternate lockfile when adding the platform" do
    skip "JRuby can't remove the ruby platform" if RUBY_ENGINE == "jruby"
    with_gemfile(<<~RUBY) do
      gem "nokogiri"

      lockfile("Gemfile.full.lock") do
        gem "rake"
      end
    RUBY
      invoke_bundler("install")

      invoke_bundler("lock --remove-platform ruby")
      invoke_bundler("lock --remove-platform x86_64-linux-musl")
      expect(File.read("Gemfile.full.lock")).not_to match(/^    nokogiri \(\d[\d.]*-x86_64-linux-musl\)$/)

      invoke_bundler("lock --add-platform ruby")
      invoke_bundler("lock --add-platform x86_64-linux-musl")

      lockfiles = [File.read("Gemfile.lock"), File.read("Gemfile.full.lock")]
      expect(lockfiles).to all(match(/^    mini_portile2 /))
      expect(lockfiles).to all(match(/^    nokogiri \(\d[\d.]*\)$/))
      expect(lockfiles).to all(match(/^    nokogiri \(\d[\d.]*-x86_64-linux-musl\)$/))
      invoke_bundler("check")
    end
  end

  it "syncs lockfiles with `bundle lock` when gems aren't installed" do
    with_gemfile("") do
      # install the plugin (`bundle lock` won't), but keep gems isolated so
      # that nothing in the Gemfile is installed
      use_local_bundle_path
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "concurrent-ruby", "1.2.2"

        lockfile do
        end

        lockfile "Gemfile.alt.lock" do
          gem "rake", "13.2.1"
        end
      RUBY

      invoke_bundler("lock")
      expect(File.read("Gemfile.lock")).to include("concurrent-ruby (1.2.2)")
      expect(File.read("Gemfile.alt.lock")).to include("concurrent-ruby (1.2.2)")
      expect(File.read("Gemfile.alt.lock")).to include("rake (13.2.1)")

      # adding a gem only to the alternate lockfile still syncs
      write_gemfile(<<~RUBY)
        gem "concurrent-ruby", "1.2.2"

        lockfile do
        end

        lockfile "Gemfile.alt.lock" do
          gem "rake", "13.2.1"
          gem "rack", "3.1.8"
        end
      RUBY
      invoke_bundler("lock")
      expect(File.read("Gemfile.alt.lock")).to include("rack (3.1.8)")

      # and a frozen `bundle lock` is happy with it (the local config would
      # override BUNDLE_FROZEN)
      invoke_bundler("config set --local frozen true")
      invoke_bundler("lock")
      invoke_bundler("config set --local frozen false")

      # it's still not installed
      expect { invoke_bundler("check") }.to raise_error(/The following gems are missing/)
    end
  end

  it "installs missing gems in secondary lockfile" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile do
        gem "concurrent-ruby", "1.2.2"
      end

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      # keep this isolated from installed gems, so that uninstalling is reliable
      use_local_bundle_path
      invoke_bundler("install")

      uninstall_local_gem("concurrent-ruby", "1.2.1")
      expect { invoke_bundler("check", env: { "BUNDLE_LOCKFILE" => "Gemfile.alt1.lock" }) }
        .to raise_error(/The following gems are missing.*concurrent-ruby \(1\.2\.1\)/m)

      invoke_bundler("install")
      expect(invoke_bundler("info concurrent-ruby",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.alt1.lock" })).to include("1.2.1")
    end
  end

  it "doesn't break outdated" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install")
      invoke_bundler("outdated")
    end
  end

  it "doesn't break env" do
    if Gem::Version.new(Gem::VERSION) < Gem::Version.new("4.1.0")
      # Bundler 4.1 writes empty hashes as `{}` in the plugin index, but `bundle env`
      # loads the older RubyGems YAMLSerializer first, which reads them as strings.
      # This affects any plugin, not just this one.
      pending "Bundler 4.1 can't read its plugin index during `bundle env` with RubyGems < 4.1"
    end

    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install")
      invoke_bundler("env")
    end
  end

  it "doesn't expand short lockfile names" do
    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.1"

      lockfile "alt" do
        gem "rake", "13.2.1"
      end
    RUBY
      invoke_bundler("install")

      # "alt" is the lockfile's actual name, not shorthand for Gemfile.alt.lock
      expect(File.exist?("alt")).to be true
      expect(File.exist?("Gemfile.alt.lock")).to be false
      expect { invoke_bundler("exec rake -v", env: { "BUNDLE_LOCKFILE" => "Gemfile.alt.lock" }) }
        .to raise_error(/Could not locate lockfile "Gemfile.alt.lock"/)
      expect(invoke_bundler("info rake", env: { "BUNDLE_LOCKFILE" => "alt" })).to include("13.2.1")
    end
  end

  it "errors if you specify a non-existent lockfile" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install")
      expect { invoke_bundler("exec rake -v", env: { "BUNDLE_LOCKFILE" => "Gemfile.alt2.lock" }) }
        .to raise_error(/Could not locate lockfile "Gemfile.alt2.lock"/)

      invoke_bundler("binstub rake")
      Bundler.with_unbundled_env do
        ENV["BUNDLE_LOCKFILE"] = "Gemfile.alt2.lock"
        expect(`bin/rake -v 2>&1`).to include('Could not locate lockfile "Gemfile.alt2.lock"')
      ensure
        ENV.delete("BUNDLE_LOCKFILE")
      end
    end
  end

  it "treats a lockfile name as a plain path, with Bundler's own BUNDLE_LOCKFILE support" do
    with_gemfile(<<~RUBY) do
      gem "rake", "13.2.1"

      lockfile "something.lock"
    RUBY
      invoke_bundler("install")

      expect(File.read("something.lock")).to include("rake (13.2.1)")
      expect(File).not_to exist("Gemfile.something.lock")
      expect(File).not_to exist("Gemfile.lock")

      env = { "BUNDLE_LOCKFILE" => "something.lock" }
      invoke_bundler("check", env:)
      expect(invoke_bundler("info rake", env:)).to include("13.2.1")
    end
  end

  it "uses BUNDLE_LOCKFILE as a plain path when no lockfiles are defined" do
    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.2"
    RUBY
      invoke_bundler("install", env: { "BUNDLE_LOCKFILE" => "custom" })

      expect(File.read("custom")).to include("concurrent-ruby (1.2.2)")
      expect(File).not_to exist("Gemfile.custom.lock")
    end
  end

  it "treats an absolute BUNDLE_LOCKFILE as a path, even without a .lock suffix" do
    with_gemfile(<<~RUBY) do
      lockfile do
        gem "concurrent-ruby", "1.2.2"
      end

      lockfile "./custom" do
        gem "concurrent-ruby", "1.3.4"
      end

      lockfile "Gemfile.custom.lock" do
        gem "concurrent-ruby", "1.3.3"
      end
    RUBY
      invoke_bundler("install")

      expect(invoke_bundler("info concurrent-ruby", env: { "BUNDLE_LOCKFILE" => File.expand_path("custom") }))
        .to include("1.3.4")
      expect(invoke_bundler("info concurrent-ruby",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.custom.lock" })).to include("1.3.3")
    end
  end

  it "uses the active lockfile in commands nested inside `bundle exec`" do
    with_gemfile(<<~RUBY) do
      lockfile active: false do
        gem "concurrent-ruby", "1.2.2"
      end

      lockfile "Gemfile.alt.lock", active: true do
        gem "concurrent-ruby", "1.3.4"
      end
    RUBY
      invoke_bundler("install")
      lockfiles = %w[Gemfile.lock Gemfile.alt.lock].to_h { |lockfile| [lockfile, File.read(lockfile)] }

      # the nested commands inherit the environment that `bundle exec` sets up
      # (including BUNDLE_LOCKFILE), instead of a clean one
      expect(invoke_bundler(%(exec ruby -e 'require "concurrent/version"; puts Concurrent::VERSION')))
        .to include("1.3.4")
      expect(invoke_bundler("exec #{bundler_bin} info concurrent-ruby")).to include("1.3.4")

      # in the same process, and a separate one
      invoke_bundler("exec #{bundler_bin} install")
      invoke_bundler("exec env #{bundler_bin} install")
      expect(lockfiles.keys.to_h { |lockfile| [lockfile, File.read(lockfile)] }).to eq lockfiles
    end
  end

  it "respects BUNDLE_LOCKFILE in a bundler command nested inside `bundle exec`" do
    with_gemfile(<<~RUBY) do
      lockfile do
        gem "concurrent-ruby", "1.2.2"
      end

      lockfile "Gemfile.alt.lock" do
        gem "concurrent-ruby", "1.3.4"
      end
    RUBY
      invoke_bundler("install")

      # the nested commands inherit the environment that `bundle exec` sets up
      # (including BUNDLE_LOCKFILE), instead of a clean one
      expect(invoke_bundler("exec #{bundler_bin} info concurrent-ruby")).to include("1.2.2")
      expect(invoke_bundler("exec env BUNDLE_LOCKFILE=Gemfile.alt.lock #{bundler_bin} info concurrent-ruby"))
        .to include("1.3.4")
    end
  end

  it "allows explicitly specifying the active lockfile" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install", env: { "BUNDLE_LOCKFILE" => "Gemfile.lock" })
    end
  end

  # so that it won't downgrade if that's all you have available
  it "installs missing deps from alternate lockfiles before syncing" do
    with_gemfile(<<~RUBY) do
      lockfile do
        gem "activemodel", ">= 6.0"
      end

      lockfile("Gemfile.rails-6.1.lock") do
        gem "activemodel", "~> 6.1.0"
      end
    RUBY
      # keep this isolated from installed gems, so that the only activemodel
      # available locally is the one we install here
      use_local_bundle_path
      install_local_gem("activemodel", "6.1.7.6")

      invoke_bundler("install --local")
      expect(invoke_bundler("info activesupport",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("6.1.7.6")

      uninstall_local_gem("activemodel", "6.1.7.6")
      install_local_gem("activemodel", "6.1.6")

      expect { invoke_bundler("check") }.to raise_error(/The following gems are missing/)
      invoke_bundler("install")

      # it should have re-installed 6.1.7.6, leaving the lockfile alone
      expect(invoke_bundler("info activemodel",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("6.1.7.6")
    end
  end

  it "doesn't warn about scoped sources when syncing" do
    with_gemfile(<<~RUBY) do
      source "https://gem.coop" do
        gem "rake", "13.2.1"
      end

      lockfile do
        gem "concurrent-ruby", "1.2.2"
      end

      lockfile "Gemfile.alt.lock" do
        gem "concurrent-ruby", "1.3.4"
      end
    RUBY
      expect(invoke_bundler("install")).not_to include("dependency API")

      replace_string("Gemfile", '"1.3.4"', '"1.3.5"')
      output = invoke_bundler("install")
      expect(output).to include("Syncing to Gemfile.alt.lock")
      expect(output).not_to include("dependency API")
    end
  end

  it "updates bundler version in secondary lockfiles" do
    with_gemfile(<<~RUBY) do
      gem "rake"

      lockfile("Gemfile.alt1.lock") do
        gem "concurrent-ruby", "1.2.1"
      end
    RUBY
      invoke_bundler("install")

      update_lockfile_bundler("Gemfile.alt1.lock", "2.4.18")

      invoke_bundler("install")

      expect(File.read("Gemfile.alt1.lock")).not_to include("2.4.18")
      expect(File.read("Gemfile.alt1.lock")).to include(Bundler::VERSION)
    end
  end

  it "only syncs once per lockfile" do
    with_gemfile(<<~RUBY) do
      gemspec

      lockfile("Gemfile.rails-6.1.lock", active: true) do
        gem "activesupport", "~> 6.1.0"
      end
    RUBY
      create_local_gem("test", subdirectory: false)
      invoke_bundler("install")
      output = invoke_bundler("install", env: { "DEBUG" => "1" })

      expect(output.split("\n").grep(/Syncing to alternate lockfiles/).length).to be 1
    end
  end

  it "syncs a lockfile whose path gem's gemspec dependencies changed" do
    with_gemfile(<<~RUBY) do
      gem "test", path: "test"

      lockfile("test/Gemfile.lock", gemfile: "test/Gemfile")
    RUBY
      create_local_gem("test", 'spec.add_dependency "concurrent-ruby", "1.2.1"')
      invoke_bundler("install")
      expect(File.read("test/Gemfile.lock")).to include("concurrent-ruby (= 1.2.1)")

      create_local_gem("test", 'spec.add_dependency "concurrent-ruby", "1.2.2"')
      output = invoke_bundler("install")

      expect(output).to include("Syncing to test/Gemfile.lock")
      expect(File.read("test/Gemfile.lock")).to include("concurrent-ruby (= 1.2.2)")
    end
  end

  it "does not re-sync lockfiles that have conflicting sub-dependencies" do
    with_gemfile(<<~RUBY) do
      # activesupport 6.0 requires minitest 5
      gem "minitest", "~> 5.1"

      lockfile do
        gem "activemodel", "~> 6.1.0"
      end

      lockfile("Gemfile.rails-6.0.lock") do
        gem "activemodel", "~> 6.0.0"
      end
    RUBY
      output = invoke_bundler("install")
      expect(output).to include("Syncing")

      output = invoke_bundler("install")
      expect(output).not_to include("Syncing")
    end
  end

  it "removes now-missing explicit dependencies from secondary lockfiles" do
    with_gemfile(<<~RUBY) do
      gem "inst-jobs", "3.1.6"
      gem "activerecord-pg-extensions"

      lockfile("Gemfile.alt.lock") {}
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "inst-jobs", "3.1.6"

        lockfile("Gemfile.alt.lock") {}
      RUBY

      invoke_bundler("install")
      expect(File.read("Gemfile.lock")).to eq File.read("Gemfile.alt.lock")
    end
  end

  it "does not evaluate the default lockfile at all if an alternate is active, " \
     "without specifying that lockfile explicitly" do
    with_gemfile(<<~RUBY) do
      gem "inst-jobs", "3.1.6"

      lockfile active: ENV["ALTERNATE"] != "1" do
        raise "evaluated!" if ENV["ALTERNATE"] == "1"
      end

      lockfile "Gemfile.alt.lock", active: ENV["ALTERNATE"] == "1" do
        gem "activerecord-pg-extensions"
      end
    RUBY
      invoke_bundler("install")

      invoke_bundler("install", env: { "ALTERNATE" => "1", "BUNDLE_LOCKFILE" => "active" })
    end
  end

  it "doesn't update versions in alternate lockfiles when syncing" do
    # first
    with_gemfile(<<~RUBY) do
      gem "rubocop", "1.45.0"

      lockfile do
        gem "activesupport", "6.0.0"
      end

      lockfile "Gemfile.rails-6.1.lock" do
        gem "activesupport", "6.1.0"
      end
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "rubocop", "~> 1.45.0"

        lockfile do
          gem "activesupport", "~> 6.0.0"
        end

        lockfile "Gemfile.rails-6.1.lock" do
          gem "activesupport", "~> 6.1.0"
        end
      RUBY

      # first, unpin, but ensure no gems update during this process
      invoke_bundler("install")

      expect(invoke_bundler("info rubocop")).to include("1.45.0")
      expect(invoke_bundler("info activesupport")).to include("6.0.0")
      expect(invoke_bundler("info rubocop",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("1.45.0")
      expect(invoke_bundler("info activesupport",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("6.1.0")

      # now, update an unrelated gem, but _only_ that gem
      # this should not update other gems in the alternate lockfiles
      invoke_bundler("update rubocop --conservative")

      expect(invoke_bundler("info rubocop")).to include("1.45.1")
      expect(invoke_bundler("info activesupport")).to include("6.0.0")
      expect(invoke_bundler("info rubocop",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("1.45.1")
      expect(invoke_bundler("info activesupport",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("6.1.0")
    end
  end

  it "doesn't update transitive dependencies of other gems in alternate lockfiles when updating a shared gem" do
    with_gemfile(<<~RUBY) do
      gem "switchman", "4.3.8"

      lockfile do
        gem "rails", "8.0.5"
      end

      lockfile "Gemfile.rails-8.1.lock" do
        gem "rails", "8.1.3"
      end
    RUBY
      use_local_bundle_path
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "switchman", "~> 4.3"

        lockfile do
          gem "rails", "~> 8.0.0"
        end

        lockfile "Gemfile.rails-8.1.lock" do
          gem "rails", "~> 8.1.0"
        end
      RUBY

      # loosening the requirements must not update anything
      invoke_bundler("install")

      alt_env = { "BUNDLE_LOCKFILE" => "Gemfile.rails-8.1.lock" }
      expect(invoke_bundler("info switchman")).to include("4.3.8")
      expect(invoke_bundler("info rails")).to include("8.0.5")
      expect(invoke_bundler("info switchman", env: alt_env)).to include("4.3.8")
      expect(invoke_bundler("info rails", env: alt_env)).to include("8.1.3")

      # only switchman should move, in both lockfiles; rails must stay put in each
      invoke_bundler("update --conservative switchman")

      expect(invoke_bundler("info switchman")).not_to include("4.3.8")
      expect(invoke_bundler("info rails")).to include("8.0.5")
      expect(invoke_bundler("info switchman", env: alt_env)).not_to include("4.3.8")
      expect(invoke_bundler("info rails", env: alt_env)).to include("8.1.3")
    end
  end

  it "uses the Gemfile's requirements when syncing, when they're loosened and gems updated at the same time" do
    with_gemfile(<<~RUBY) do
      gem "rubocop", "1.45.0"
      gem "parser", "3.2.1.0"

      lockfile {}
      lockfile("Gemfile.alt.lock") {}
    RUBY
      use_local_bundle_path
      invoke_bundler("install")

      # the lockfiles still require parser to be exactly 3.2.1.0
      write_gemfile(<<~RUBY)
        gem "rubocop", "~> 1.45"
        gem "parser", ">= 3.2.1.0"

        lockfile {}
        lockfile("Gemfile.alt.lock") {}
      RUBY
      invoke_bundler("update --conservative rubocop parser")

      # nothing else should move in the main lockfile, and the alternate lockfile should match it
      expect(invoke_bundler("info parser --version").strip).not_to eq("3.2.1.0")
      expect(File.read("Gemfile.alt.lock")[/^GEM\n.*?\n\n/m]).to eq(File.read("Gemfile.lock")[/^GEM\n.*?\n\n/m])
    end
  end

  it "updates gems that are only in an alternate lockfile when they're in the way of syncing" do
    with_gemfile(<<~RUBY) do
      gem "activesupport", "7.0.8"
      gem "minitest", "~> 5.25"

      lockfile {}

      lockfile "Gemfile.alt.lock" do
        gem "activerecord", "7.0.8"
      end
    RUBY
      use_local_bundle_path
      invoke_bundler("install")

      # activerecord, which is only in the alternate lockfile, requires exactly activesupport 7.0.8
      write_gemfile(<<~RUBY)
        gem "activesupport", ">= 7.0.8"
        gem "minitest", "~> 5.25"

        lockfile {}

        lockfile "Gemfile.alt.lock" do
          gem "activerecord", ">= 7.0.8"
        end
      RUBY
      invoke_bundler("update --conservative activesupport")

      alt_env = { "BUNDLE_LOCKFILE" => "Gemfile.alt.lock" }
      version = invoke_bundler("info activesupport --version").strip
      expect(version).not_to eq("7.0.8")
      expect(invoke_bundler("info activesupport --version", env: alt_env).strip).to eq(version)
      expect(invoke_bundler("info activerecord --version", env: alt_env).strip).to eq(version)
    end
  end

  it "keeps transitive dependencies in sync, even when the intermediate deps are conflicting" do
    orig_gemfile = <<~RUBY
      gem 'datadog', '~> 2.0'

      lockfile do
        gem "activesupport", "6.0.0"
      end

      lockfile "Gemfile.rails-6.1.lock" do
        gem "activesupport", "6.1.0"
      end
    RUBY

    with_gemfile("") do
      # install once with nothing so that it doesn't try to lock every single
      # platform available for FFI
      invoke_bundler("install")

      write_gemfile(orig_gemfile)
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        # the oldest version that supports Ruby 4.0, and with a different libdatadog than the latest
        gem 'datadog', '~> 2.24.0'

        lockfile do
          gem "activesupport", "~> 6.0.0"
        end

        lockfile "Gemfile.rails-6.1.lock" do
          gem "activesupport", "~> 6.1.0"
        end
      RUBY

      FileUtils.cp("Gemfile.rails-6.1.lock", "Gemfile.rails-6.1.lock.orig")
      # roll back to datadog 2.24.0
      invoke_bundler("install")

      # loosen the requirement to allow > 2.24, but with it locked to
      # 2.24. But act like the alternate lockfile didn't get updated
      write_gemfile(orig_gemfile)
      FileUtils.cp("Gemfile.rails-6.1.lock.orig", "Gemfile.rails-6.1.lock")

      # now a plain install should sync the alternate lockfile, rolling it back too
      invoke_bundler("install")

      expect(invoke_bundler("info datadog")).to include("2.24.0")
      expect(invoke_bundler("info datadog",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("2.24.0")
    end
  end

  it "doesn't mind source variants next to the java variants that the parent lockfile doesn't have" do
    skip "only JRuby leaves the ruby platform out, but still has source variants" unless RUBY_ENGINE == "jruby"

    orig_gemfile = <<~RUBY
      gem 'datadog', '~> 2.0'

      lockfile do
        gem "activesupport", "6.0.0"
      end

      lockfile "Gemfile.rails-6.1.lock" do
        gem "activesupport", "6.1.0"
      end
    RUBY

    with_gemfile("") do
      # nothing is installed, so resolving the alternate lockfile has to be done remotely, which can see
      # (and keeps) the source variant of gems next to their java variants
      use_local_bundle_path
      invoke_bundler("install")

      write_gemfile(orig_gemfile)
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem 'datadog', '~> 2.24.0'

        lockfile do
          gem "activesupport", "~> 6.0.0"
        end

        lockfile "Gemfile.rails-6.1.lock" do
          gem "activesupport", "~> 6.1.0"
        end
      RUBY
      FileUtils.cp("Gemfile.rails-6.1.lock", "Gemfile.rails-6.1.lock.orig")
      invoke_bundler("install")

      write_gemfile(orig_gemfile)
      FileUtils.cp("Gemfile.rails-6.1.lock.orig", "Gemfile.rails-6.1.lock")

      # the parent lockfile ends up with only the java variant of ffi when it's synced (because its
      # requirements changed), but the alternate lockfile still has the source variant
      expect(File.read("Gemfile.rails-6.1.lock")).to match(/^    ffi \(\d[\d.]*\)$/)

      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).not_to match(/^    ffi \(\d[\d.]*\)$/)
      expect(invoke_bundler("info datadog",
                            env: { "BUNDLE_LOCKFILE" => "Gemfile.rails-6.1.lock" })).to include("2.24.0")
    end
  end

  it "syncs gems whose platforms changed slightly" do
    skip "sqlite3 is a C extension, which JRuby can't build" if RUBY_ENGINE == "jruby"

    with_gemfile(<<~RUBY) do
      gem "sqlite3", "~> 1.7"

      lockfile("Gemfile.all.lock") {}
    RUBY
      invoke_bundler("install")

      write_gemfile(<<~RUBY)
        gem "sqlite3"

        lockfile("Gemfile.all.lock") {}
      RUBY
      invoke_bundler("install")

      expect(invoke_bundler("info sqlite3")).to include("1.7.3")
      expect(invoke_bundler("info sqlite3", env: { "BUNDLE_LOCKFILE" => "Gemfile.all.lock" })).to include("1.7.3")

      invoke_bundler("update sqlite3")
      expect(invoke_bundler("info sqlite3")).not_to include("1.7.3")
      expect(invoke_bundler("info sqlite3", env: { "BUNDLE_LOCKFILE" => "Gemfile.all.lock" })).not_to include("1.7.3")
    end
  end

  it "syncs ruby version" do
    with_gemfile(<<~RUBY) do
      gem "concurrent-ruby", "1.2.2"

      lockfile do
        ruby ">= 2.1"
      end

      lockfile "Gemfile.alt.lock" do
      end
    RUBY
      invoke_bundler("install")

      expect(File.read("Gemfile.lock")).to include(Bundler::RubyVersion.system.to_s)
      expect(File.read("Gemfile.alt.lock")).to include(Bundler::RubyVersion.system.to_s)

      update_lockfile_ruby("Gemfile.alt.lock", "ruby 2.1.0p0")

      expect do
        invoke_bundler("check")
      end.to raise_error(/ruby \(ruby 2.1.0p0\) in Gemfile.alt.lock does not match the parent lockfile's version/)

      update_lockfile_ruby("Gemfile.alt.lock", nil)
      expect do
        invoke_bundler("check")
      end.to raise_error(/ruby \(<none>\) in Gemfile.alt.lock does not match the parent lockfile's version/)

      invoke_bundler("install")
      expect(File.read("Gemfile.alt.lock")).to include(Bundler::RubyVersion.system.to_s)

      update_lockfile_ruby("Gemfile.lock", "ruby 2.6.0p0")
      update_lockfile_ruby("Gemfile.alt.lock", nil)

      invoke_bundler("install")
      expect(File.read("Gemfile.alt.lock")).to include("ruby 2.6.0p0")
    end
  end

  it "ignores installation errors when an alternate lockfile specifies a gem " \
     "version incompatible with the current ruby" do
    # These gems only have a single (ruby) platform with an upper bound on the ruby
    # version, so there's no compatible variant for bundler to fall back to. The first
    # version is compatible with the current ruby, and the second is not.
    gem_name, version, incompatible_version = case RUBY_VERSION
                                              when "4.0"..."4.1" then %w[datadog 2.24.0 2.23.0]
                                              when "3.4"..."3.5" then %w[datadog 2.2.0 2.1.0]
                                              when "3.3"..."3.4" then %w[ddtrace 1.13.1 1.12.1]
                                              when "3.2"..."3.3" then %w[ddtrace 1.13.1 0.54.2]
                                              else raise "Pick gem versions for ruby #{RUBY_VERSION}"
                                              end
    # the profiling native extension isn't relevant here, and can fail to build
    # (e.g. when debase-ruby_core_source doesn't have headers for this exact ruby)
    env = { "DD_PROFILING_NO_EXTENSION" => "true" }

    with_gemfile(<<~RUBY) do
      gem "#{gem_name}", "#{version}"

      lockfile do
      end

      lockfile "Gemfile.alt.lock" do
      end
    RUBY
      # keep this isolated from installed gems; otherwise bundler will just
      # re-resolve to a compatible version that happens to be installed
      use_local_bundle_path
      invoke_bundler("install", env:)
      FileUtils.rm_rf(local_gem_dir)

      # Transform this back into an unpinned gem otherwise bundler won't think
      # the incompatible version needs to be installed
      replace_string("Gemfile", "gem \"#{gem_name}\", \"#{version}\"", "gem \"#{gem_name}\"")
      replace_string("Gemfile.lock", "#{gem_name} (= #{version})", gem_name)
      replace_string("Gemfile.alt.lock", "#{gem_name} (= #{version})", gem_name)

      replace_lockfile_pin("Gemfile.lock", gem_name, incompatible_version)
      replace_lockfile_pin("Gemfile.alt.lock", gem_name, incompatible_version)

      expect { invoke_bundler("check") }
        .to raise_error(/The following gems are missing.*#{gem_name} \(#{Regexp.escape(incompatible_version)}\)/m)

      invoke_bundler("install", env:)
    end
  end

  it "doesn't error when no lockfiles are defined but ruby version is set" do
    with_gemfile(<<~RUBY) do
      gem "nokogiri"

      ruby ">= 2.1"
    RUBY
      invoke_bundler("install")
    end
  end

  it "allows an alternate lockfile to have additional sources" do
    with_gemfile("") do
      create_local_gem("git_gem")
      Dir.chdir("git_gem") do
        `git init -q && git add . && git -c user.email=spec@example.com -c user.name=spec commit -qm initial`
      end
      write_gemfile(<<~RUBY)
        gem "concurrent-ruby", "1.2.2"

        lockfile "Gemfile.alt.lock" do
          gem "git_gem", git: #{File.expand_path("git_gem").inspect}
        end
      RUBY
      invoke_bundler("install")
      expect(File.read("Gemfile.alt.lock")).to include("GIT\n")
      expect(File.read("Gemfile.lock")).not_to include("GIT\n")

      expect(invoke_bundler("install")).not_to include("Syncing")
      expect(invoke_bundler("check")).not_to include("do not match")
      expect(invoke_bundler("check", env: { "BUNDLE_LOCKFILE" => "Gemfile.alt.lock" })).not_to include("do not match")
    end
  end

  it "fixes an alternate lockfile whose git source doesn't match the Gemfile's" do
    with_gemfile("") do
      create_local_gem("git_gem")
      Dir.chdir("git_gem") do
        `git init -q && git add . && git -c user.email=spec@example.com -c user.name=spec commit -qm initial`
      end
      repo = File.expand_path("git_gem")
      write_gemfile(<<~RUBY)
        gem "git_gem", git: #{repo.inspect}

        lockfile "Gemfile.alt.lock" do
        end
      RUBY
      invoke_bundler("install")

      # the same repository, but written differently (which Bundler treats as a
      # different source, and hasn't checked out)
      replace_string("Gemfile.alt.lock", "remote: #{repo}\n", "remote: file://#{repo}\n")
      expect { invoke_bundler("check") }
        .to raise_error(/The sources in Gemfile.alt.lock do not match Gemfile.\n  Only in Gemfile.alt.lock: file:/)

      invoke_bundler("install")
      expect(File.read("Gemfile.alt.lock")).to include("remote: #{repo}\n")
      invoke_bundler("check")
    end
  end

  it "syncs git sources that have updated" do
    with_gemfile(<<~RUBY) do
      gem "rspecq", github: "instructure/rspecq"

      lockfile "Gemfile.alt.lock" do
      end
    RUBY
      invoke_bundler("install")
      # an older commit, but with the same version as main
      replace_lockfile_git_pin("b32030382a6eb14a691f355efcaa037d45394859")
      invoke_bundler("install")

      expect(invoke_bundler("info rspecq")).to include("b320303")

      invoke_bundler("update rspecq")
      expect(invoke_bundler("info rspecq")).not_to include("b320303")
    end
  end

  it "syncs a gem whose upper bound is removed by an override" do
    with_gemfile("") do
      create_local_gem("capped", 'spec.add_dependency "concurrent-ruby", "< 1.2"')
      write_gemfile(<<~RUBY)
        gem "capped", path: "capped"
        override "concurrent-ruby", version: :ignore_upper

        lockfile "Gemfile.alt.lock" do
        end
      RUBY
      invoke_bundler("install")
      synced = File.read("Gemfile.alt.lock")

      replace_lockfile_pin("Gemfile.alt.lock", "concurrent-ruby", "1.2.2")
      invoke_bundler("install")

      expect(File.read("Gemfile.alt.lock")).to eq synced
    end
  end
end
