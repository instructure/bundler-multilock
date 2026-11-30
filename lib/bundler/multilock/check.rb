# frozen_string_literal: true

require_relative "cache"

module Bundler
  module Multilock
    class Check
      class << self
        def run
          new.run
        end
      end

      # @param check_installed [true, false]
      #   If gems must be installed (not just locked) for a lockfile to be valid.
      #   `bundle lock` doesn't install anything, so it shouldn't care.
      def initialize(cache = Cache.new, check_installed: true)
        @cache = cache
        @check_installed = check_installed
      end

      def run(skip_base_checks: false)
        return true unless Bundler.default_lockfile(force_original: true).exist?

        success = true
        unless skip_base_checks
          default_lockfile_definition = Multilock.default_lockfile_definition
          default_lockfile_definition ||= { gemfile: Bundler.default_gemfile,
                                            lockfile: Bundler.default_lockfile(force_original: true) }
          base_check(default_lockfile_definition)
        end
        Multilock.lockfile_definitions.each do |lockfile_name, lockfile_definition|
          next if lockfile_name == Bundler.default_lockfile(force_original: true)

          unless lockfile_name.exist?
            Bundler.ui.error("Lockfile #{lockfile_name} does not exist.")
            success = false
            next
          end

          success &&= base_check(lockfile_definition) && deep_check(lockfile_definition)
        end
        success
      end

      # this is mostly equivalent to the built in checks in `bundle check`, but even
      # more conservative, and returns false instead of exiting on failure
      def base_check(lockfile_definition, check_missing_deps: false)
        lockfile_name = lockfile_definition[:lockfile]
        default_root = Bundler.root

        result = @cache.base_check(lockfile_name) do
          next false unless lockfile_name.file?

          Multilock.prepare_block = lockfile_definition[:prepare]
          # root needs to be set so that paths are output relative to the correct root in the lockfile
          Bundler.root = lockfile_definition[:gemfile].dirname

          lockfile_path = lockfile_name.relative_path_from(Dir.pwd)
          gemfile_path = lockfile_definition[:gemfile].relative_path_from(Dir.pwd)

          # (as the default lockfile, so that it isn't swapped for the active one)
          definition = Bundler.with_default_lockfile(lockfile_name) do
            Definition.build(lockfile_definition[:gemfile], lockfile_name, false)
          end
          @cache.record_dependency_options(lockfile_name, dependency_options(definition))
          unless definition.send(:current_platform_locked?)
            next base_check_failed("#{lockfile_path} does not include the current platform " \
                                   "(#{Bundler.local_platform}).")
          end
          # the lockfile's sources don't match the Gemfile's (like a different
          # git remote); also, resolving would try to fetch the new source
          if definition.instance_variable_get(:@source_changes)
            next base_check_failed(source_changes_message(definition, lockfile_path, gemfile_path))
          end

          # a path gem's gemspec changed (like a new dependency version); frozen definitions
          # reuse the lockfile's resolution, and never notice
          if definition.instance_variable_get(:@path_changes)
            next base_check_failed("#{lockfile_path} is out of date, because the gemspecs for path gems changed.")
          end

          begin
            definition.validate_runtime!
            not_installed = @check_installed ? Bundler.ui.silence { definition.missing_specs } : []
          rescue RubyVersionMismatch, GemNotFound, SolveFailure, GitError => e
            next base_check_failed("Could not check #{lockfile_path}: #{e.message}")
          end

          if Bundler.ui.error?
            not_installed.each do |spec|
              @cache.log_missing_spec(spec)
            end
          end

          next false unless not_installed.empty?
          # without checking installed gems, nothing above notices a dependency
          # that was added to the Gemfile but isn't locked yet
          unless @check_installed || definition.no_resolve_needed?
            next base_check_failed("#{lockfile_path} is out of date, because #{definition.send(:change_reason)}.")
          end

          # (and even when checking installed gems, a dependency like a path gem
          # or plugin can be "installed" without being locked)
          unlocked = definition.dependencies.map(&:name) - definition.locked_gems.dependencies.keys
          unless unlocked.empty?
            next base_check_failed("#{lockfile_path} is missing dependencies from #{gemfile_path}: " \
                                   "#{unlocked.join(", ")}.")
          end

          # cache a sentinel so that we can share a cache regardless of the check_missing_deps argument
          next :missing_deps unless (definition.locked_gems.dependencies.values - definition.dependencies).empty?

          true
        end

        return !check_missing_deps if result == :missing_deps

        result
      ensure
        Multilock.prepare_block = nil
        Bundler.root = default_root
      end

      # @return [false]
      def base_check_failed(message) # rubocop:disable Naming/PredicateMethod -- not a predicate
        Bundler.ui.error(message)
        false
      end

      # @param definition [Definition]
      # @return [Hash<String, Array<Hash>>] how the Gemfile limits the variants of the gems it has dependencies
      #   for, by gem name (see {Cache#record_dependency_options})
      def dependency_options(definition)
        # (a gem can be declared more than once, like in blocks for different platforms)
        definition.dependencies.group_by(&:name).filter_map do |name, dependencies|
          declarations = dependencies.map do |dependency|
            platforms = if dependency.platforms.any?
                          definition.platforms.select do |platform|
                            dependency.expanded_platforms.include?(Gem::Platform.generic(platform))
                          end
                        end
            { force_ruby: dependency.force_ruby_platform ? true : false, platforms: }
          end

          # (a declaration that isn't limited at all is for every platform, so that's what the gem is)
          next if declarations.any? { |declaration| !declaration[:force_ruby] && declaration[:platforms].nil? }

          [name, declarations]
        end.to_h
      end

      def source_changes_message(definition, lockfile_path, gemfile_path)
        locked = definition.locked_gems.sources
        current = definition.send(:sources).lock_sources
        only_locked = locked.reject { |source| current.include?(source) }
        only_current = current.reject { |source| locked.include?(source) }

        message = "The sources in #{lockfile_path} do not match #{gemfile_path}."
        message << "\n  Only in #{lockfile_path}: #{only_locked.join(", ")}" unless only_locked.empty?
        message << "\n  Only in #{gemfile_path}: #{only_current.join(", ")}" unless only_current.empty?
        message
      end

      # @param unneeded_specs [Array<LazySpecification>]
      # @param parser [LockfileParser]
      # @return [Array<LazySpecification>] the specs that are only in the lockfile because of the given specs
      #   (which aren't included), because they're needed with them, and not without them
      def specs_only_needed_by(unneeded_specs, parser)
        specs_by_name = parser.specs.group_by(&:name)
        reachable_without = lambda do |excluded|
          reachable = Set.new
          pending = parser.dependencies.keys
          until pending.empty?
            name = pending.shift
            next unless reachable.add?(name)

            specs_by_name[name]&.each do |spec|
              next if excluded.any? { |unneeded| unneeded.equal?(spec) }

              pending.concat(spec.dependencies.map(&:name))
            end
          end
          reachable
        end

        needed = reachable_without.call([])
        still_needed = reachable_without.call(unneeded_specs)
        parser.specs.select do |spec|
          needed.include?(spec.name) && !still_needed.include?(spec.name) &&
            unneeded_specs.none? { |unneeded| unneeded.equal?(spec) }
        end
      end

      # checks that every gem has a checksum, and that gems in common (same version
      # and source) with the parent lockfile have the same checksums
      def checksums_valid?(parser, parent_parser, lockfile_path)
        parent_specs = parent_parser.specs.to_h { |spec| [spec.full_name, spec] }
        invalid = parser.specs.select do |spec|
          next false unless spec.source.is_a?(Source::Rubygems)

          checksums = spec.source.checksum_store.checksums_to_lock(spec.full_name)
          unless checksums
            Bundler.ui.error("#{lockfile_path} is missing a checksum for #{spec.lock_name}.")
            next true
          end

          parent_spec = parent_specs[spec.full_name]
          next false unless parent_spec && parent_spec.source == spec.source

          parent_checksums = parent_spec.source.checksum_store.checksums_to_lock(spec.full_name)
          next false if parent_checksums.nil? || checksums == parent_checksums

          Bundler.ui.error("The checksum for #{spec.lock_name} in #{lockfile_path} " \
                           "does not match the parent lockfile's (#{parent_checksums}).")
          true
        end
        invalid.empty?
      end

      # this checks for mismatches between the parent lockfile and the given lockfile,
      # and for pinned dependencies in lockfiles requiring them
      def deep_check(lockfile_definition, conflicts: nil)
        lockfile_name = lockfile_definition[:lockfile]
        @cache.deep_check(lockfile_name) do
          success = true
          proven_pinned = Set.new
          needs_pin_check = []
          parser = @cache.parser(lockfile_name)
          lockfile_path = lockfile_name.relative_path_from(Dir.pwd)
          parent_lockfile_name = lockfile_definition[:parent]
          parent_parser = @cache.parser(parent_lockfile_name)
          unless parser.platforms == parent_parser.platforms
            Bundler.ui.error("The platforms in #{lockfile_path} do not match the parent lockfile.")
            success = false
          end
          unless parser.bundler_version == parent_parser.bundler_version
            Bundler.ui.error("bundler (#{parser.bundler_version}) in #{lockfile_path} " \
                             "does not match the parent lockfile's version (@#{parent_parser.bundler_version}).")
            success = false
          end
          unless parser.ruby_version == parent_parser.ruby_version
            Bundler.ui.error("ruby (#{parser.ruby_version || "<none>"}) in #{lockfile_path} " \
                             "does not match the parent lockfile's version (#{parent_parser.ruby_version}).")
            success = false
          end
          unless !parser.checksums == !parent_parser.checksums
            Bundler.ui.error("The parent lockfile #{parent_parser.checksums ? "has" : "does not have"} checksums, " \
                             "but #{lockfile_path} #{parser.checksums ? "does" : "does not"}.")
            success = false
          end
          if parser.checksums && parent_parser.checksums && !checksums_valid?(parser, parent_parser, lockfile_path)
            success = false
          end

          # the variants of gems don't depend on the platforms that are listed, so check them separately
          same_source = lambda do |spec, parent_spec|
            Multilock.same_source?(spec, parent_spec, lockfile_name, parent_lockfile_name)
          end
          stale_variants, missing_variants = Multilock.variant_drift(
            parser.specs,
            parent_parser.specs,
            parser.platforms,
            parent_parser.platforms,
            dependency_names: parser.dependencies.keys,
            dependency_options: @cache.dependency_options(lockfile_name),
            same_source:
          )
          stale_variants += specs_only_needed_by(stale_variants, parser) unless stale_variants.empty?

          # the source variants of gems that the parent only has other variants of don't have to be in the
          # parent lockfile, and aren't additional dependencies (nor are the gems that only they need).
          # (but the ones the parent does have are just like any other gem, with dependencies that are needed)
          parent_versions = parent_parser.specs.group_by { |spec| [spec.name, spec.version] }
          source_variants = parser.specs.select do |spec|
            next false unless spec.platform == Gem::Platform::RUBY
            next false unless (parent_variants = parent_versions[[spec.name, spec.version]])

            parent_variants.none? { |parent_spec| parent_spec.platform == Gem::Platform::RUBY } &&
              parent_variants.any? do |parent_spec|
                Multilock.same_source?(spec, parent_spec, lockfile_name, parent_lockfile_name)
              end
          end
          exempt_from_pins = stale_variants + source_variants
          exempt_from_pins += specs_only_needed_by(exempt_from_pins, parser) unless source_variants.empty?
          unless stale_variants.empty? && missing_variants.empty?
            parent_path = parent_lockfile_name.relative_path_from(Dir.pwd)
            if stale_variants.any?
              Bundler.ui.error("#{lockfile_path} has gem variants that #{parent_path} doesn't " \
                               "(#{stale_variants.map { |spec| spec.lock_name.strip }.join(", ")}), " \
                               "so it is out of sync with it.")
            end
            if missing_variants.any?
              Bundler.ui.error("#{lockfile_path} is missing gem variants that #{parent_path} has " \
                               "(#{missing_variants.map { |spec| spec.lock_name.strip }.join(", ")}), " \
                               "so it is out of sync with it.")
            end
            if Bundler.frozen_bundle?
              Bundler.ui.error("That can't be fixed while the bundle is frozen. Run `bundle install` " \
                               "without frozen mode, and commit the updated #{lockfile_path}.")
            end
            success = false
          end
          exempt_from_pins = exempt_from_pins.to_set { |spec| [spec.name, spec.version] }

          # look through top-level explicit dependencies for pinned requirements
          if lockfile_definition[:enforce_pinned_additional_dependencies]
            find_pinned_dependencies(proven_pinned, parser.dependencies.each_value)
          end

          # check for conflicting requirements (and build list of pins, in the same loop)
          parser.specs.each do |spec|
            parent_spec = @cache.find_matching_spec(parent_lockfile_name, spec)

            if lockfile_definition[:enforce_pinned_additional_dependencies]
              # look through what this spec depends on, and keep track of all pinned requirements
              find_pinned_dependencies(proven_pinned, spec.dependencies)

              # (already reported, and not actually additional)
              needs_pin_check << spec unless parent_spec || exempt_from_pins.include?([spec.name, spec.version])
            end

            next unless parent_spec

            next if parent_spec.version == spec.version &&
                    Multilock.same_source?(spec, parent_spec, lockfile_name, parent_lockfile_name)

            # the version in the parent lockfile cannot possibly satisfy the requirements
            # in this lockfile, and vice versa, so we assume it's intentional and allow it
            if @cache.conflicting_requirements?(lockfile_name, parent_lockfile_name, spec, parent_spec)
              # we're allowing it to differ from the parent, so pin check requirement comes into play
              needs_pin_check << spec if lockfile_definition[:enforce_pinned_additional_dependencies]
              next
            end

            Bundler.ui.error("#{spec}#{spec.git_version} in #{lockfile_path} " \
                             "does not match the parent lockfile's version " \
                             "(@#{parent_spec.version}#{parent_spec.git_version}); " \
                             "this may be due to a conflicting requirement, which would require manual resolution.")
            conflicts&.add(spec.name)
            success = false
          end

          # now that we have built a list of every gem that is pinned, go through
          # the gems that were in this lockfile, but not the parent lockfile, and
          # ensure it's pinned _somehow_
          needs_pin_check.each do |spec|
            pinned = case spec.source
                     when Source::Git
                       spec.source.ref == spec.source.revision
                     when Source::Path
                       true
                     when Source::Rubygems
                       proven_pinned.include?(spec.name)
                     else
                       false
                     end

            next if pinned

            message = "#{spec} in #{lockfile_path} has not been pinned to a specific version,  " \
                      "which is required since it is not part of the parent lockfile."
            message << " Be sure to set the ref to a commit hash for git sources." if spec.source.is_a?(Source::Git)
            Bundler.ui.error(message)
            success = false
          end

          success
        end
      end

      private

      def find_pinned_dependencies(proven_pinned, dependencies)
        dependencies.each do |dependency|
          dependency.requirement.requirements.each do |requirement|
            proven_pinned << dependency.name if requirement.first == "="
          end
        end
      end
    end
  end
end
