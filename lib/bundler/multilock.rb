# frozen_string_literal: true

require_relative "multilock/ext/bundler"
require_relative "multilock/ext/definition"
require_relative "multilock/ext/dsl"
require_relative "multilock/ext/plugin/dsl"
require_relative "multilock/ext/runtime"
require_relative "multilock/ext/shared_helpers"
require_relative "multilock/ext/source"
require_relative "multilock/ext/source_list"
require_relative "multilock/preamble"
require_relative "multilock/version"

module Bundler
  module Multilock
    class << self
      # @!visibility private
      attr_reader :lockfile_definitions
      # @!visibility private
      attr_accessor :prepare_block

      # @param lockfile [String] The lockfile path (defaults to Gemfile.lock)
      # @param builder [Dsl] The Bundler DSL
      # @param gemfile [String, nil]
      #   The Gemfile for this lockfile (defaults to Gemfile)
      # @param active [Boolean]
      #   If this lockfile should be the default (instead of Gemfile.lock)
      #   BUNDLE_LOCKFILE will still override a lockfile tagged as active
      # @param parent [String] The parent lockfile to sync dependencies from.
      #   Also used for comparing enforce_pinned_additional_dependencies against.
      # @param enforce_pinned_additional_dependencies [true, false]
      #   If dependencies are present in this lockfile that are not present in the
      #   default lockfile, enforce that they are pinned.
      # @yield
      #   Block executed only when this lockfile is active.
      # @return [true, false] if the lockfile is the active lockfile
      def add_lockfile(lockfile = nil, # rubocop:disable Naming/PredicateMethod -- not a predicate
                       builder:,
                       gemfile: nil,
                       active: nil,
                       parent: nil,
                       enforce_pinned_additional_dependencies: false,
                       &block)
        # remembered for gems that need to be kept for the primary lockfile, even if it was never
        # declared and an alternate lockfile is active (which may use its own Gemfile)
        @primary_gemfile ||= Bundler.default_gemfile
        @primary_lockfile ||= Bundler.default_lockfile(force_original: true)

        active = true if active.nil? && lockfile_definitions.empty? && lockfile.nil? && gemfile.nil?

        # if a gemfile was provided, but not a lockfile, infer the default lockfile for that gemfile
        lockfile ||= "#{gemfile}.lock" if gemfile
        lockfile = expand_lockfile(lockfile)

        raise ArgumentError, "Lockfile #{lockfile} is already defined" if lockfile_definitions.key?(lockfile)

        env_lockfile_names = self.env_lockfile_names
        unless env_lockfile_names.empty?
          active = (active && env_lockfile_names.include?("active")) ||
                   env_lockfile_names.any? { |name| expand_lockfile(name) == lockfile }
        end

        if active && (old_active = lockfile_definitions.each_value.find { |definition| definition[:active] })
          raise ArgumentError, "Only one lockfile (#{old_active[:lockfile]}) can be flagged as active"
        end

        parent = expand_lockfile(parent)
        if parent != Bundler.default_lockfile(force_original: true) &&
           !lockfile_definitions.key?(parent) &&
           !parent.exist?
          raise ArgumentError, "Parent lockfile #{parent} is not defined"
        end

        lockfile_definitions[lockfile] = (lockfile_def = {
          gemfile: (gemfile && Bundler.root.join(gemfile).expand_path) || Bundler.default_gemfile,
          lockfile:,
          active:,
          prepare: block,
          parent:,
          enforce_pinned_additional_dependencies:
        })

        # If they're using BUNDLE_LOCKFILE, then they really do want to
        # use a particular lockfile, and it overrides whatever they
        # dynamically set in their gemfile
        if env_lockfile_names.empty? &&
           %i[check install lock update].include?(cli&.current_command_chain&.first)
          # always use Gemfile.lock for `bundle check`, `bundle install`,
          # `bundle lock`, and `bundle update`.
          active = lockfile == Bundler.default_lockfile(force_original: true)
        end

        if active
          block&.call
          Bundler.default_lockfile = lockfile

          # we started evaluating the project's primary gemfile, but got told to use a lockfile
          # associated with a different Gemfile. so we need to evaluate that Gemfile instead
          if lockfile_def[:gemfile] != Bundler.default_gemfile
            # share a cache between all lockfiles
            Bundler.cache_root = Bundler.root
            ENV["BUNDLE_GEMFILE"] = lockfile_def[:gemfile].to_s
            Bundler.root = Bundler.default_gemfile.dirname
            Bundler.default_lockfile = lockfile

            # that Gemfile should declare its plugins too, but they may already be declared
            builder.allow_duplicate_plugins_in(Bundler.default_gemfile)
            builder.eval_gemfile(Bundler.default_gemfile)

            return false
          end
        end
        true
      end

      # @!visibility private
      def after_install_all(install: true)
        loaded!
        previous_recursive = @recursive

        return if lockfile_definitions.empty?
        return if env_lockfile # explicitly working against a single lockfile

        # must be running `bundle cache`
        return unless Bundler.default_lockfile == Bundler.default_lockfile(force_original: true)

        require_relative "multilock/check"

        if Bundler.frozen_bundle? && !install
          # only do the checks if we're frozen
          # `bundle lock` doesn't install anything
          exit 1 unless Check.new(check_installed: false).run
          return
        end

        # this hook will be called recursively when it has to install gems
        # for a secondary lockfile. defend against that
        return if @recursive

        @recursive = true

        require "tempfile"
        require_relative "multilock/lockfile_generator"

        Bundler.ui.debug("Syncing to alternate lockfiles")

        default_root = Bundler.root

        cache = Cache.new
        checker = Check.new(cache, check_installed: install)
        synced_any = false
        local_parser_cache = {}
        Bundler.settings.temporary(cache_all_platforms: true, suppress_install_using_messages: true) do
          lockfile_definitions.each do |lockfile_name, lockfile_definition|
            # we already wrote the default lockfile
            next if lockfile_name == Bundler.default_lockfile(force_original: true)

            # root needs to be set so that paths are output relative to the correct root in the lockfile
            Bundler.root = lockfile_definition[:gemfile].dirname

            relative_lockfile = lockfile_name.relative_path_from(Dir.pwd)

            # already up to date?
            up_to_date = false
            conflicts = Set.new
            Bundler.settings.temporary(frozen: true) do
              Bundler.ui.silence do
                up_to_date = checker.base_check(lockfile_definition, check_missing_deps: true) &&
                             checker.deep_check(lockfile_definition, conflicts:)
              end
            end
            next if up_to_date

            # a missing lockfile that enforces pinned additional dependencies has nothing
            # to be out of sync with, so even a frozen bundle just generates it
            generate_missing = Bundler.frozen_bundle? && !lockfile_name.exist? &&
                               lockfile_definition[:enforce_pinned_additional_dependencies]

            if Bundler.frozen_bundle? && !generate_missing
              # if we're frozen, you have to use the pre-existing lockfile
              unless lockfile_name.exist?
                Bundler.ui.error("The bundle is locked, but #{relative_lockfile} is missing. " \
                                 "Please make sure you have checked #{relative_lockfile} " \
                                 "into version control before deploying.")
                exit 1
              end

              Bundler.ui.info("Installing gems for #{relative_lockfile}...")
              write_lockfile(lockfile_definition, lockfile_name, cache, install:)
            else
              Bundler.ui.info("Syncing to #{relative_lockfile}...")
              synced_any = true

              parent_lockfile_name = lockfile_definition[:parent]
              parent_root = parent_lockfile_name.dirname
              parent_specs = cache.specs(parent_lockfile_name)

              # adjust locked paths from the parent lockfile to be relative to _this_ gemfile
              adjusted_parent_lockfile_contents =
                cache.contents(parent_lockfile_name).gsub(/PATH\n  remote: ([^\n]+)\n/) do |remote|
                  remote_path = Pathname.new($1)
                  next remote if remote_path.absolute?

                  relative_remote_path = remote_path.expand_path(parent_root).relative_path_from(Bundler.root).to_s
                  remote.sub($1, relative_remote_path)
                end

              # add a source for the current gem
              gem_spec = parent_specs.dig(File.basename(Bundler.root), "ruby")

              if gem_spec
                adjusted_parent_lockfile_contents += <<~TEXT
                  PATH
                    remote: .
                    specs:
                  #{gem_spec.to_lock}
                TEXT
              end

              added_platforms = []
              removed_platforms = []
              unlock_gems = Set.new
              if lockfile_name.exist?
                # if the lockfile already exists, "merge" it together
                parent_lockfile = if adjusted_parent_lockfile_contents == cache.contents(lockfile_name)
                                    cache.parser(parent_lockfile_name)
                                  else
                                    local_parser_cache[adjusted_parent_lockfile_contents] ||=
                                      LockfileParser.new(adjusted_parent_lockfile_contents)
                                  end
                lockfile = cache.parser(lockfile_name)

                dependency_changes = false

                requirements, overrides = gemfile_constraints(lockfile_definition)
                cache.record_overrides(lockfile_name, overrides)

                precedences, unlock_gems = spec_precedences(
                  cache,
                  lockfile_name,
                  parent_lockfile_name,
                  conflicts,
                  gemfile_requirements: requirements
                )

                lockfile.sources.map! do |source|
                  parent_lockfile.sources.find { |s| s == source } || source
                end
                # replace any duplicate specs with what's in the parent lockfile
                lockfile.specs.map! do |spec|
                  parent_spec = cache.find_matching_spec(parent_specs, spec)
                  next spec unless parent_spec
                  next spec if precedences[spec.name] == :self

                  dependency_changes ||= spec != parent_spec

                  if spec.source != parent_spec.source
                    parent_spec = parent_spec.dup
                    parent_spec.source = spec.source
                  end
                  parent_spec
                end

                # the parent's versions might depend on gems this lockfile didn't need before.
                # without them, Bundler considers the lockfile broken, and ignores what's
                # locked in it, which can update everything
                names = lockfile.specs.to_set(&:name)
                pending = lockfile.specs.dup
                until pending.empty?
                  pending.shift.dependencies.each do |dependency|
                    next if names.include?(dependency.name) || !(dependency_specs = parent_specs[dependency.name])

                    names << dependency.name
                    dependency_changes = true
                    dependency_specs.each_value do |dependency_spec|
                      source = dependency_spec.source
                      lockfile.sources << source unless lockfile.sources.include?(source)
                      lockfile.specs << dependency_spec
                      pending << dependency_spec
                    end
                  end
                end

                # leave the lockfile's platforms alone, and let Bundler add and remove them itself
                # (in write_lockfile), like `bundle lock --add-platform` and `--remove-platform`,
                # so that it also adds or removes the gems needed for them
                removed_platforms = lockfile.platforms - parent_lockfile.platforms
                added_platforms = parent_lockfile.platforms - lockfile.platforms

                # the lockfiles can agree on platforms, but still not on the variants of gems for them (perhaps
                # due to merging of semantics conflicts), so clean up and/or add any missing variants.
                # (the parent lockfile's specs have had their paths rebased to be relative to this lockfile)
                same_source = lambda do |spec, parent_spec|
                  same_source?(spec, parent_spec, lockfile_name, lockfile_name)
                end
                stale_variants, missing_variants = variant_drift(
                  lockfile.specs,
                  parent_lockfile.specs,
                  lockfile.platforms,
                  parent_lockfile.platforms,
                  dependency_names: lockfile.dependencies.keys,
                  dependency_options: cache.dependency_options(lockfile_name),
                  same_source:
                )
                stale_variants.map(&:platform).uniq.each do |platform|
                  entries = matching_platforms(lockfile.platforms, platform)
                  # Bundler can only remove a platform that's listed (and gems can have variants for
                  # platforms, like ruby, that never are)
                  lockfile.platforms << platform if entries.empty?
                  removed_platforms |= entries.empty? ? [platform] : entries
                end
                missing_variants.map(&:platform).uniq.each do |platform|
                  # (only platforms that the parent still lists)
                  entries = matching_platforms(lockfile.platforms, platform) & parent_lockfile.platforms
                  # and it can only add a platform that isn't listed
                  lockfile.platforms.reject! { |entry| entries.include?(entry) }
                  added_platforms |= entries
                end
                removed_platforms -= added_platforms
                lockfile.instance_variable_set(:@ruby_version, parent_lockfile.ruby_version)
                unless lockfile.bundler_version == parent_lockfile.bundler_version
                  unlocking_bundler = parent_lockfile.bundler_version
                  lockfile.instance_variable_set(:@bundler_version, parent_lockfile.bundler_version)
                end

                new_contents = LockfileGenerator.generate(lockfile)
              else
                # no lockfile? just start out with the parent lockfile's contents to inherit its
                # locked gems
                new_contents = adjusted_parent_lockfile_contents
              end

              had_changes = false
              # Now build a definition based on the given Gemfile, with the combined lockfile
              Tempfile.create do |temp_lockfile|
                temp_lockfile.write(new_contents)
                temp_lockfile.flush

                # Bundler refuses to write a lockfile when frozen, which we need to allow in the case
                # of a missing lockfile that enforces pinned dependencies.
                Bundler.settings.temporary(frozen: generate_missing ? false : Bundler.frozen_bundle?) do
                  had_changes ||= write_lockfile(lockfile_definition,
                                                 temp_lockfile.path,
                                                 cache,
                                                 install:,
                                                 dependency_changes:,
                                                 unlocking_bundler:,
                                                 added_platforms:,
                                                 removed_platforms:,
                                                 unlock_gems:)
                end
              end
              cache.invalidate_lockfile(lockfile_name) if had_changes
            end
          end
        ensure
          Bundler.root = default_root
        end

        exit 1 unless checker.run(skip_base_checks: !synced_any)
      ensure
        @recursive = previous_recursive
      end

      # @!visibility private
      def loaded!
        return if loaded?

        @loaded = true
        if lockfile_definitions.empty?
          # nothing for Multilock to manage; use BUNDLE_LOCKFILE as a plain path, like Bundler would
          if env_lockfile && !env_lockfile_names.include?("active")
            Bundler.default_lockfile = Pathname.new(File.expand_path(env_lockfile))
          end
          return
        end

        return unless lockfile_definitions.each_value.none? { |definition| definition[:active] }

        if env_lockfile_names.any? { |name| expand_lockfile(name) == Bundler.default_lockfile(force_original: true) }
          return
        end

        raise GemfileNotFound, "Could not locate lockfile #{env_lockfile.inspect}" if env_lockfile

        # Gemfile.lock isn't explicitly specified, otherwise it would be active
        default_lockfile_definition = self.default_lockfile_definition
        return unless default_lockfile_definition && default_lockfile_definition[:active] == false

        raise GemfileEvalError, "No lockfiles marked as active"
      end

      # @!visibility private
      def loaded?
        @loaded
      end

      # @!visibility private
      # The BUNDLE_LOCKFILE the user asked for, if any, as close as possible to
      # how they wrote it
      def env_lockfile
        env_lockfile_and_recovered&.first
      end

      # @!visibility private
      # What BUNDLE_LOCKFILE could have been written as; usually just one
      # thing (see #env_lockfile_and_recovered)
      #
      # @return [Array<String>]
      def env_lockfile_names
        lockfile, recovered = env_lockfile_and_recovered
        return [] unless lockfile
        return [lockfile] if recovered

        # we can't tell if Bundler expanded "active" to an absolute path,
        # or if it was written that way, so allow either
        relative = Pathname.new(lockfile).relative_path_from(Pathname.pwd).to_s
        (relative == "active") ? [lockfile, relative] : [lockfile]
      end

      # @!visibility private
      # @param lockfile_definition [Hash]
      # @return [Array(Hash<String, Gem::Requirement>, Array<Bundler::Override>)] the requirements that the
      #   lockfile's Gemfile has for its dependencies, which are only in the lockfile itself after it's synced,
      #   and its overrides
      def gemfile_constraints(lockfile_definition)
        gemfile = lockfile_definition[:gemfile]
        prepare_block = lockfile_definition[:prepare]

        builder = Dsl.new
        builder.eval_gemfile(gemfile, &prepare_block) if prepare_block
        builder.eval_gemfile(gemfile)
        requirements = builder.dependencies.group_by(&:name).to_h do |name, dependencies|
          requirement = Gem::Requirement.new(dependencies.flat_map { |dependency| dependency.requirement.as_list })
          [name, overridden_requirement(builder.overrides, name, requirement)]
        end
        [requirements, builder.overrides]
      end

      # @!visibility private
      # @return [Gem::Requirement] +requirement+ for the gem +name+, with any +version:+ override applied
      def overridden_requirement(overrides, name, requirement)
        override = Override.find_for(overrides, name, :version)
        override ? override.apply_to(requirement) : requirement
      end

      # @!visibility private
      # Decides, for each gem in a lockfile that is also in its parent lockfile, which one's version wins when
      # syncing the lockfile.
      #
      # A gem follows the parent, unless something that's staying as it is requires its version, and the
      # parent can't use that version either (so it's different on purpose). Gems that follow the parent
      # have different requirements from what they had, so they don't count. Neither do gems that nothing
      # needs any more, once the others follow the parent. If the parent can use the version, the gems that
      # are in the way have to be updated instead, so they're unlocked. And they also don't count, since
      # they'll have different requirements, once they're updated.
      #
      # Each of those can change the others, so this starts out assuming that every gem that's different from
      # the parent is going to follow it, and repeats, until that matches which ones actually do. And then
      # repeats that, until the gems that are unlocked don't change.
      #
      # @param cache [Cache]
      # @param lockfile_name [Pathname]
      # @param parent_lockfile_name [Pathname]
      # @param conflicts [Set<String>] names of gems that are out of sync, with no reason to be
      # @param gemfile_requirements [Hash<String, Gem::Requirement>, nil]
      #   the requirements of the lockfile's Gemfile. The lockfile's own copy of them may be about to change
      # @return [Array(Hash<String, Symbol>, Set<String>)]
      #   gem name to +:parent+ or +:self+, and the names of the gems that have to be unlocked for the ones
      #   that follow the parent to be able to
      def spec_precedences(cache, lockfile_name, parent_lockfile_name, conflicts, gemfile_requirements: nil)
        parent_specs = cache.specs(parent_lockfile_name)
        own_specs = cache.specs(lockfile_name)
        roots = gemfile_requirements&.keys || cache.parser(lockfile_name).dependencies.keys

        # every platform variant of a gem gets replaced with its parent's, so any of them can change
        variants = Hash.new { |hash, name| hash[name] = [] }
        cache.parser(lockfile_name).specs.each do |spec|
          next unless (parent_spec = cache.find_matching_spec(parent_specs, spec))

          variants[spec.name] << [spec, parent_spec]
        end
        # (and the ones that the variants the lockfile has are replaced with)
        matched = variants.transform_values { |gem_variants| gem_variants.map(&:last).uniq }

        # other variants of a gem that follows the parent, that the parent doesn't have a counterpart for,
        # are kept as they are
        unmatched = cache.parser(lockfile_name).specs.select do |spec|
          variants.key?(spec.name) && !cache.find_matching_spec(parent_specs, spec)
        end.group_by(&:name)

        # a gem can change what it depends on without changing its version (like a git gem)
        differing = variants.select do |_name, gem_variants|
          gem_variants.any? { |spec, parent_spec| spec_changed?(spec, parent_spec) }
        end.keys

        # the variants that stay, but that cleaning up the variants after replacing the gems will remove
        counterparts = {}.compare_by_identity
        variants.each_value do |gem_variants|
          gem_variants.each { |spec, parent_spec| counterparts[spec] = parent_spec }
        end
        removed = lambda do |following_parent|
          merged = cache.parser(lockfile_name).specs.map do |spec|
            following_parent.include?(spec.name) ? counterparts.fetch(spec, spec) : spec
          end
          stale, = variant_drift(merged,
                                 cache.parser(parent_lockfile_name).specs,
                                 cache.parser(lockfile_name).platforms,
                                 cache.parser(parent_lockfile_name).platforms,
                                 dependency_names: roots.to_a,
                                 dependency_options: cache.dependency_options(lockfile_name),
                                 same_source: lambda do |spec, parent_spec|
                                   same_source?(spec, parent_spec, lockfile_name, parent_lockfile_name)
                                 end)
          stale.to_set & unmatched.values.flatten
        end

        # the specs of gems that only the parent has, that this lockfile could get (if the Gemfile can use them)
        importable = lambda do |name|
          parent_specs[name]&.values&.select do |spec|
            !gemfile_requirements&.key?(name) || gemfile_requirements[name].satisfied_by?(spec.version)
          end
        end

        unneeded = lambda do |following_parent, removed_variants|
          staying = unmatched.transform_values { |specs| specs.reject { |spec| removed_variants.include?(spec) } }
          own_specs.keys.to_set - needed_gems(roots, own_specs, importable, following_parent, matched, staying)
        end

        unlock = Set.new
        loop do
          precedences, blockers = converge_precedences(cache,
                                                       lockfile_name,
                                                       parent_lockfile_name,
                                                       variants,
                                                       conflicts.to_set | differing,
                                                       differing:,
                                                       unlock:,
                                                       removed:,
                                                       unneeded:,
                                                       roots:,
                                                       importable:,
                                                       retained: unmatched.values.flatten.to_set,
                                                       gemfile_requirements:)

          return [precedences, unlock] if blockers.subset?(unlock)

          unlock |= blockers
        end
      end

      # @!visibility private
      # (see #spec_precedences)
      # @param variants [Hash<String, Array<Array(LazySpecification, LazySpecification)>>]
      #   gem name to each of its specs, and its spec in the parent lockfile
      # @param out_of_sync [Set<String>] the gems assumed to follow the parent to start with
      # @param differing [Array<String>] the gems that follow the parent, if they can
      # @param unlock [Set<String>] gems that are already going to be unlocked
      # @param removed [#call] given the gems that follow the parent, the variants that stay as they are, but
      #   that are going to be removed
      # @param unneeded [#call] given the gems that follow the parent, and the variants that are going to be
      #   removed, the gems that nothing needs any more
      # @param roots [Enumerable<String>] the names of the gems that are in the Gemfile
      # @param importable [#call] given the name of a gem that only the parent has, the specs of it that could be used
      # @param retained [Set<LazySpecification>] variants of gems that stay as they are, even if the gem follows
      #   the parent
      # @return [Array(Hash<String, Symbol>, Set<String>)] the precedences, and the gems that are in the way
      def converge_precedences(cache,
                               lockfile_name,
                               parent_lockfile_name,
                               variants,
                               out_of_sync,
                               differing:,
                               unlock:,
                               removed:,
                               unneeded:,
                               roots:,
                               importable:,
                               retained:,
                               gemfile_requirements:)
        seen = Set.new
        own_specs = cache.specs(lockfile_name)
        # what gems are replaced with, which is all of the variants of gems that this lockfile gets
        matched = variants.transform_values { |gem_variants| gem_variants.map(&:last).uniq }
        effective_specs = ->(name) { matched[name] || importable.call(name) }

        loop do
          removed_now = removed.call(out_of_sync)
          unneeded_now = unneeded.call(out_of_sync, removed_now)
          ignored = out_of_sync | unneeded_now | unlock
          # (a variant that stays doesn't require anything, if nothing needs the gem any more, or it's updated,
          # or it's going to be removed)
          kept = retained.reject do |spec|
            unneeded_now.include?(spec.name) || unlock.include?(spec.name) || removed_now.include?(spec)
          end

          # gems that only the parent has, that gems following the parent bring along, require things too
          # (but not gems that won't be needed any more, and only for the variants that are used)
          following = out_of_sync - unneeded_now
          following |= imported_gems(effective_specs, own_specs, following, roots)

          blockers = Set.new
          precedences = variants.to_h do |name, gem_variants|
            follow_parent = true
            blocking_gems = Set.new

            gem_variants.each do |spec, parent_spec|
              next if spec.version == parent_spec.version

              blocking = cache.blocking_dependents(lockfile_name,
                                                   name,
                                                   parent_spec.version,
                                                   ignored,
                                                   retained: kept,
                                                   gemfile_requirements:)

              # something that's still needed, and not out of sync, requires this version. if that's the
              # Gemfile, it can't be changed. if the parent lockfile is also unable to use this version, it's
              # different on purpose, unless a gem following the parent requires it to change. otherwise it
              # still follows the parent, and what's in the way has to be updated, to be able to
              if blocking.include?(nil) ||
                 (blocking.any? &&
                  !cache.requirements_satisfied?(parent_lockfile_name, name, spec.version) &&
                  !required_to_change?(cache.reverse_dependencies(parent_lockfile_name)[name] & following,
                                       effective_specs,
                                       name,
                                       spec.version))
                follow_parent = false
              else
                blocking_gems.merge(blocking)
              end
            end

            blockers.merge(blocking_gems) if follow_parent
            [name, follow_parent ? :parent : :self]
          end

          replaced = differing.select { |name| precedences[name] == :parent }.to_set
          # (what a gem depends on can change which gems are needed in either direction, so it's possible,
          # but unlikely, to go in circles. Bundler will sort out what's left over, in that case)
          return [precedences, blockers] if replaced == out_of_sync || !seen.add?(replaced)

          out_of_sync = replaced
        end
      end

      # @!visibility private
      # @param dependents [Enumerable<String>] gems that are following the parent, that depend on the gem in the
      #   parent lockfile
      # @param effective_specs [#call] given a gem's name, the specs in the parent lockfile that it's replaced with
      # @return [true, false] if what any of the gems require from the parent lockfile excludes +version+ of +name+
      def required_to_change?(dependents, effective_specs, name, version)
        dependents.any? do |dependent|
          effective_specs.call(dependent)&.any? do |spec|
            spec.dependencies.any? do |dependency|
              dependency.name == name && !dependency.requirement.satisfied_by?(version)
            end
          end
        end
      end

      # @!visibility private
      # @return [true, false] if syncing +spec+ to +parent_spec+ changes what it is, or what it depends on
      def spec_changed?(spec, parent_spec)
        return true unless spec.version == parent_spec.version

        dependencies = lambda do |other|
          other.dependencies.map { |dependency| [dependency.name, dependency.requirement.as_list.sort] }.sort
        end
        dependencies.call(spec) != dependencies.call(parent_spec)
      end

      # @!visibility private
      # @param roots [Enumerable<String>] the names of the gems that are in the Gemfile
      # @param specs [Hash<String, Hash<Object, LazySpecification>>] a lockfile's specs
      # @param importable [#call] given the name of a gem that only the parent has, the specs of it that could be used
      # @param following_parent [Set<String>] gems that will have their dependencies from the parent lockfile
      # @param matched [Hash<String, Array<LazySpecification>>]
      #   the specs in the parent lockfile that the variants of gems are replaced with
      # @param unmatched [Hash<String, Array<LazySpecification>>]
      #   variants of gems that stay as they are, even for gems that are following the parent
      # @return [Set<String>] the names of the gems that are needed by the Gemfile, once the gems that are
      #   following the parent do
      def needed_gems(roots, specs, importable, following_parent, matched, unmatched)
        needed = Set.new
        pending = roots.to_a.dup
        until pending.empty?
          name = pending.shift
          next unless needed.add?(name)

          variants = if following_parent.include?(name) && matched.key?(name)
                       matched[name] + unmatched.fetch(name, [])
                     elsif specs[name]
                       specs[name].values
                     else
                       # (a gem that the parent has, that this lockfile will get)
                       importable.call(name)
                     end
          variants&.each { |spec| pending.concat(spec.dependencies.map(&:name)) }
        end
        needed
      end

      # @!visibility private
      # @param effective_specs [#call] given a gem's name, the specs in the parent lockfile that it's replaced with
      # @param specs [Hash<String, Hash<Object, LazySpecification>>] the lockfile's specs
      # @param following_parent [Set<String>] gems that will have their dependencies from the parent lockfile
      # @param roots [Enumerable<String>] the names of the gems that are in the Gemfile
      # @return [Set<String>] the names of the gems that the parent lockfile has, that the lockfile doesn't, but
      #   will get, because the Gemfile or the gems following the parent need them
      def imported_gems(effective_specs, specs, following_parent, roots)
        imported = Set.new
        pending = following_parent.to_a
        # (a gem that was just added to the Gemfile)
        roots.each do |name|
          pending << name if !specs.key?(name) && effective_specs.call(name) && imported.add?(name)
        end
        until pending.empty?
          effective_specs.call(pending.shift)&.each do |spec|
            spec.dependencies.each do |dependency|
              next if specs.key?(dependency.name) || !imported.add?(dependency.name)

              pending << dependency.name
            end
          end
        end
        imported
      end

      # @!visibility private
      # Finds variants of gems (a gem version for a particular platform) that are in only one of two lockfiles,
      # even though both of them have that version of the gem (or this one has a version left behind next to
      # one the parent has), and the platform is one that only one of them is for. The source variant of a
      # gem is never stale for a version of it that the parent lockfile has.
      #
      # The lockfiles can't be compared by their platforms alone, since gems can have variants for platforms
      # (like ruby) that aren't listed, and what gems this lockfile needs on each platform depends on what its
      # Gemfile declares (see {#gems_needed_on}). A variant is only missing if this lockfile needs the gem for
      # the platform, and would use that variant.
      #
      # Gems that this lockfile has `platforms:` or `force_ruby_platform` for, and gems that it gets from a
      # different source than the parent lockfile does, aren't expected to have the same variants.
      #
      # @param specs [Array<LazySpecification>]
      # @param parent_specs [Array<LazySpecification>]
      # @param platforms [Array<Gem::Platform, String>] the platforms listed in the lockfile for +specs+
      # @param parent_platforms [Array<Gem::Platform, String>] the platforms listed in the parent lockfile
      # @param dependency_names [Array<String>, nil]
      #   the gems that are dependencies in the Gemfile for +specs+ (nil if it's not known, so any gem is needed)
      # @param dependency_options [Hash<String, Array<Hash>>] see {Cache#record_dependency_options}
      # @param same_source [#call] given a spec and a parent lockfile spec, if they're from the same source
      # @return [Array(Array<LazySpecification>, Array<LazySpecification>)]
      #   the variants only in +specs+ (that the parent lockfile's platforms don't include), and the ones only in
      #   +parent_specs+ (that +platforms+ do include, and +specs+ need)
      def variant_drift(specs,
                        parent_specs,
                        platforms,
                        parent_platforms,
                        dependency_names: nil,
                        dependency_options: {},
                        same_source: ->(spec, parent_spec) { spec.source == parent_spec.source })
        ours = specs.group_by { |spec| [spec.name, spec.version] }
        theirs = parent_specs.group_by { |spec| [spec.name, spec.version] }
        ours_by_name = specs.group_by(&:name)

        # a version of a gem that the parent doesn't have is left behind (instead of intentionally different)
        # if this lockfile also has a version of that gem that the parent lockfile does have
        left_behind = lambda do |spec|
          ours_by_name[spec.name].any? do |other|
            other.version != spec.version &&
              theirs[[other.name, other.version]]&.any? { |parent| same_platform?(parent.platform, other.platform) }
          end
        end

        # (other variants of the gem from a different source are expected to be different)
        # (and the source of this lockfile's spec is always the first one to compare)
        from_same_source = ->(spec, parents) { parents.any? { |parent| same_source.call(spec, parent) } }

        stale = specs.select do |spec|
          next false if matching_platforms(parent_platforms, spec.platform).any?
          # Bundler keeps (or adds) the source variant of a gem next to the platform specific ones, whether
          # or not the ruby platform is listed, so it's not stale for a version of the gem that the parent has
          next false if spec.platform == Gem::Platform::RUBY && theirs.key?([spec.name, spec.version])

          if (parent_variants = theirs[[spec.name, spec.version]])
            from_same_source.call(spec, parent_variants) &&
              parent_variants.none? { |parent| same_platform?(parent.platform, spec.platform) }
          else
            left_behind.call(spec)
          end
        end

        # the variants of the parent lockfile that this lockfile would use, for the platforms they both have,
        # when it doesn't have a variant it can use instead on that platform
        missing = Set.new
        platforms.each do |platform|
          next if parent_platforms.none? { |other| same_platform?(other, platform) }

          gems_needed_on(platform, ours_by_name, dependency_names, dependency_options).each do |name, force_ruby|
            # (a gem that's forced to the ruby platform only uses its source variant)
            target = force_ruby ? Gem::Platform::RUBY : platform

            # (not every gem that's needed is in the lockfile, like bundler itself)
            ours_by_name.fetch(name, []).map(&:version).uniq.each do |version|
              next unless (parent_variants = theirs[[name, version]])

              variants = ours[[name, version]]
              MatchPlatform.select_best_platform_match(parent_variants, target).each do |expected|
                # (both lockfiles have to list the platform. if the parent doesn't, its variant is just a
                # source variant that Bundler kept, and this lockfile having removed the platform is what
                # needs to sync)
                next unless matching_platforms(platforms, expected.platform).any? &&
                            matching_platforms(parent_platforms, expected.platform).any?
                next unless variants.any? { |variant| same_source.call(variant, expected) }

                missing << expected unless usable_instead?(variants, expected, target)
              end
            end
          end
        end
        missing = missing.to_a

        [stale, missing]
      end

      # @!visibility private
      # If a variant of a gem (that the lockfile has) could be used on a platform in place of a variant of the
      # same gem from the parent lockfile, because it's at least as specific to the platform.
      #
      # @param variants [Array<LazySpecification>] the variants of the gem that the lockfile has
      # @param expected [LazySpecification] the variant of the gem from the parent lockfile
      # @param platform [Gem::Platform, String] the platform the variants would be used for
      def usable_instead?(variants, expected, platform)
        specificity = ->(spec) { Gem::Platform.platform_specificity_match(spec.platform, platform) }

        MatchPlatform.select_best_platform_match(variants, platform).any? do |variant|
          specificity.call(variant) <= specificity.call(expected)
        end
      end

      # @!visibility private
      # The gems that a Gemfile needs on a platform, the same way Bundler works them out for a lockfile
      # (see Bundler::Materialization): starting with the dependencies in the Gemfile that are for the
      # platform, and then what the variant of each gem that would be used for the platform depends on.
      # (A variant of a gem for a different platform may depend on different gems.)
      #
      # A gem can be declared in the Gemfile more than once, such as for different platforms, and only the
      # declarations for the platform are considered.
      #
      # @param platform [Gem::Platform, String] one of the platforms listed in the lockfile
      # @param specs_by_name [Hash<String, Array<LazySpecification>>] the specs of the lockfile
      # @param dependency_names [Array<String>, nil] the gems that are dependencies in the Gemfile
      #   (nil if it's not known, so any gem is needed)
      # @param dependency_options [Hash<String, Array<Hash>>] see {Cache#record_dependency_options}
      # @return [Hash<String, true or false>] the gems that are needed, and if only the source variant is used
      def gems_needed_on(platform, specs_by_name, dependency_names, dependency_options)
        declarations_for = lambda do |name|
          dependency_options.fetch(name, []).select do |declaration|
            declaration[:platforms].nil? || declaration[:platforms].any? { |other| same_platform?(other, platform) }
          end
        end

        pending = if dependency_names
                    dependency_names.select do |name|
                      !dependency_options.key?(name) || declarations_for.call(name).any?
                    end
                  else
                    specs_by_name.keys
                  end

        needed = {}
        until pending.empty?
          name = pending.shift
          next if needed.key?(name)

          declarations = declarations_for.call(name)
          force_ruby = declarations.any? && declarations.all? { |declaration| declaration[:force_ruby] }
          needed[name] = force_ruby
          next unless (variants = specs_by_name[name])

          # (not `force_ruby:`, since that changes the specs)
          selected = MatchPlatform.select_best_platform_match(variants, force_ruby ? Gem::Platform::RUBY : platform)
          selected.each { |spec| pending.concat(spec.dependencies.map(&:name)) }
        end
        needed
      end

      # @!visibility private
      # @return [true, false] if two specs, from different lockfiles, are from the same source
      def same_source?(spec, parent_spec, lockfile_name, parent_lockfile_name)
        # have to ensure Path sources are relative to their lockfile before comparing
        if [parent_spec.source, spec.source].grep(Source::Path).length == 2
          lockfile_name
            .dirname
            .join(spec.source.path)
            .ascend
            .any?(parent_lockfile_name.dirname.join(parent_spec.source.path))
        else
          parent_spec.source == spec.source
        end
      end

      # @!visibility private
      # @return [true, false] if gems for each platform could be used for the other (since a gem
      #   for Linux can be used for musl, but a musl gem can't be used for Linux), and both are for the same
      #   CPU (since a gem for a universal CPU can be used for any, but isn't the same as one for a specific one)
      def same_platform?(platform, other)
        return platform == other unless platform.is_a?(Gem::Platform) && other.is_a?(Gem::Platform)

        platform.cpu == other.cpu &&
          platform === other && other === platform # rubocop:disable Style/CaseEquality -- Gem::Platform's match
      end

      # @!visibility private
      # @param platforms [Array<Gem::Platform, String>] platforms listed in a lockfile
      # @param platform [Gem::Platform, String] the platform of a gem variant
      # @return [Array<Gem::Platform, String>] the listed platforms that the variant could be used for
      def matching_platforms(platforms, platform)
        # (a gem for Linux can be used on musl, but not the other way around, and only the ruby platform
        # uses source variants)
        platforms.select do |other|
          if platform.is_a?(Gem::Platform) && other.is_a?(Gem::Platform)
            platform === other # rubocop:disable Style/CaseEquality -- Gem::Platform's match
          else
            platform == other
          end
        end
      end

      # @!visibility private
      # @return [Bundler::CLI, nil] the bundler command that's running, if any
      def cli
        # Bundler autoloads its CLI, so it's only running if it's already loaded
        # (and checking that the constant is defined doesn't tell us that)
        return unless cli_loaded? && CLI.respond_to?(:instance)

        CLI.instance
      end

      # @!visibility private
      # Whether plugins.rb is being loaded by `bundle plugin install` (or a
      # Gemfile's `plugin` command), as opposed to being loaded from the plugin
      # index for some other bundle command
      def installing_plugin?
        caller_locations.any? do |location|
          location.base_label == "register_plugin" && location.path.end_with?("bundler/plugin.rb")
        end
      end

      # @!visibility private
      def cli_loaded?
        Bundler.autoload?(:CLI).nil? && !defined?(Bundler::CLI).nil?
      end

      # @!visibility private
      def reset!
        @lockfile_definitions = {}
        @loaded = false
        @primary_gemfile = nil
        @primary_lockfile = nil
      end

      # @!visibility private
      def default_lockfile_definition
        lockfile_definitions[Bundler.default_lockfile(force_original: true)]
      end

      # @!visibility private
      # The definitions of the other lockfiles, when working with all of them (so not with
      # BUNDLE_LOCKFILE), for packaging gems from all of them. Their gems need to have been
      # installed already, by a regular `bundle install`.
      #
      # @return [Array<Definition>]
      def alternate_definitions
        return [] if lockfile_definitions.empty? || env_lockfile

        # the primary lockfile doesn't have to be declared
        candidates = lockfile_definitions.values
        if @primary_lockfile && !lockfile_definitions.key?(@primary_lockfile)
          candidates += [{ gemfile: @primary_gemfile, lockfile: @primary_lockfile, prepare: nil }]
        end

        default_root = Bundler.root
        candidates.filter_map do |lockfile_definition|
          lockfile = lockfile_definition[:lockfile]
          # the one Bundler is already working with, which may be an alternate lockfile flagged as active
          next if lockfile == Bundler.default_lockfile
          next unless lockfile.exist?

          Bundler.root = lockfile_definition[:gemfile].dirname
          builder = Dsl.new
          prepare_block = lockfile_definition[:prepare]
          builder.eval_gemfile(lockfile_definition[:gemfile], &prepare_block) if prepare_block
          builder.eval_gemfile(lockfile_definition[:gemfile])
          # (as the default lockfile, so that it isn't swapped for the active one)
          Bundler.with_default_lockfile(lockfile) { builder.to_definition(lockfile, {}) }
        end
      ensure
        Bundler.root = default_root if default_root
      end

      private

      # @return [Array(String, true or false), nil]
      #   BUNDLE_LOCKFILE, and if it's known to be exactly how the user wrote it
      def env_lockfile_and_recovered
        lockfile = ENV.fetch("BUNDLE_LOCKFILE", nil)
        return if lockfile.nil? || lockfile.empty?
        # not expanded by Bundler (yet)
        return [lockfile, true] unless Pathname.new(lockfile).absolute?

        # Bundler expands BUNDLE_LOCKFILE to an absolute path, relative to the
        # current directory, but remembers the original value. That original
        # is inherited by nested bundler commands though, so make sure it's
        # actually the one that was expanded.
        original = ENV.fetch("#{EnvironmentPreserver::BUNDLER_PREFIX}BUNDLE_LOCKFILE", nil)
        if original == EnvironmentPreserver::INTENTIONALLY_NIL
          # Bundler sets BUNDLE_LOCKFILE to the default lockfile for subprocesses
          # when nobody asked for a particular lockfile
          return if lockfile == Bundler.default_lockfile(force_original: true).to_s
        elsif original && File.expand_path(original) == lockfile
          return [original, true]
        end

        [lockfile, false]
      end

      def expand_lockfile(lockfile)
        # use absolute paths
        lockfile = Bundler.root.join(lockfile).expand_path if lockfile
        # use the default lockfile (Gemfile.lock) if none was given
        lockfile || Bundler.default_lockfile(force_original: true)
      end

      # Gems resolved from what's installed locally don't have checksums. Copy
      # them from the parent lockfile for gems in common (so that they match),
      # or else compute them from cached gems (without fetching anything).
      #
      # @return [Array] specs that still don't have checksums
      def fill_checksums(definition, parent_lockfile, cache)
        return [] if Bundler.frozen_bundle? || !definition.locked_checksums

        require "rubygems/package"

        parent_specs = cache.parser(parent_lockfile).specs.to_h { |spec| [spec.full_name, spec] }
        definition.resolve.select do |spec|
          next false unless spec.source.is_a?(Source::Rubygems)

          store = spec.source.checksum_store
          if (parent_spec = parent_specs[spec.full_name]) &&
             parent_spec.source == spec.source &&
             (checksums = parent_spec.source.checksum_store.checksums_to_lock(spec.full_name))
            checksums.split(",").each do |checksum|
              store.replace(spec, Checksum.from_lock(checksum, parent_lockfile.to_s))
            end
          end
          next false unless store.missing?(spec) || store.empty?(spec)

          cached_gem = spec.source.cached_built_in_gem(spec, local: true)
          store.register(spec, Checksum.from_gem_package(Gem::Package.new(cached_gem))) if cached_gem
          store.missing?(spec) || store.empty?(spec)
        end
      end

      # Resolves with only local gems. Bundler warns that scoped sources don't
      # implement a dependency API when they're restricted to local gems, but
      # that's expected here; if this fails, we resolve remotely instead.
      def resolve_locally(definition)
        definition.define_singleton_method(:non_dependency_api_warning) { nil }
        definition.resolve_with_cache!
      ensure
        definition.singleton_class.remove_method(:non_dependency_api_warning)
      end

      # @return [true, false] if running with `--local`, so nothing should be fetched
      def local_only?
        cli&.options&.[]("local") ? true : false
      end

      def write_lockfile(lockfile_definition,
                         lockfile,
                         cache,
                         install:,
                         dependency_changes: false,
                         unlocking_bundler: false,
                         added_platforms: [],
                         removed_platforms: [],
                         unlock_gems: Set.new)
        prepare_block = lockfile_definition[:prepare]

        gemfile = lockfile_definition[:gemfile]
        # use avoid Definition.build, so that we don't have to evaluate
        # the gemfile multiple times, each time we need a separate definition
        builder = Dsl.new
        builder.eval_gemfile(gemfile, &prepare_block) if prepare_block
        builder.eval_gemfile(gemfile)
        if !builder.instance_variable_get(:@ruby_version) &&
           (parent_lockfile = lockfile_definition[:parent]) &&
           (parent_lockfile_definition = lockfile_definitions[parent_lockfile]) &&
           (parent_ruby_version_requirement = parent_lockfile_definition[:ruby_version_requirement])
          builder.instance_variable_set(:@ruby_version, parent_ruby_version_requirement)
        end

        unlock = { bundler: unlocking_bundler }
        # only the gems that are in the way of syncing with the parent
        unless unlock_gems.empty?
          unlock[:gems] = unlock_gems.to_a
          unlock[:conservative] = true
        end
        definition = builder.to_definition(lockfile, unlock)
        definition.instance_variable_set(:@dependency_changes, dependency_changes) if dependency_changes
        added_platforms.each { |platform| definition.add_platform(platform) }
        removed_platforms.each { |platform| definition.remove_platform(platform) }

        # match the parent lockfile in whether there are checksums
        unless Bundler.frozen_bundle?
          parent_checksums = cache.parser(lockfile_definition[:parent]).checksums
          if parent_checksums && !definition.locked_checksums
            definition.add_checksums
          elsif !parent_checksums && definition.locked_checksums
            definition.instance_variable_set(:@locked_checksums, false)
          end
        end

        current_lockfile = lockfile_definition[:lockfile]
        definition.instance_variable_set(:@lockfile_contents, current_lockfile.read) if current_lockfile.exist?

        orig_definition = definition.dup # we might need it twice
        # `dup` shares the platforms array, and resolving locally changes it (like dropping the ruby platform,
        # and adding the local platform) before it might fail, which would leave a remote resolution
        # starting from the wrong platforms
        orig_definition.instance_variable_set(:@platforms, definition.instance_variable_get(:@platforms).dup)

        # install gems for the exact current version of the lockfile
        # this ensures it doesn't re-resolve with only (different)
        # local gems after you've pulled down an update to the lockfile
        # from someone else
        if current_lockfile.exist? && install
          Bundler.settings.temporary(frozen: true) do
            # it keeps the same sources as the builder, which now shares with
            # `definition` above; give it its own copy to avoid stomping on it.
            # Building a definition also points each dependency at that
            # definition's sources, so the dependencies need their own copies too.
            # Otherwise `definition` is left with dependencies from sources it
            # doesn't control, and a remote resolution can't reach them.
            builder.instance_variable_set(
              :@sources,
              builder.instance_variable_get(:@sources).dup
            )
            builder.instance_variable_set(
              :@dependencies,
              builder.instance_variable_get(:@dependencies).map(&:dup)
            )

            current_definition = builder.to_definition(current_lockfile, {})
            # if something has changed, we skip this step; it's unlocking anyway
            next unless current_definition.no_resolve_needed?

            resolve_locally(current_definition)
            if current_definition.missing_specs.any?
              cache.invalidate_checks(current_lockfile)
              Bundler.with_default_lockfile(current_lockfile) do
                Installer.install(gemfile.dirname, current_definition, {})
              end
            end
          rescue RubyVersionMismatch, GemNotFound, SolveFailure, InstallError, ProductionError
            # ignore
          end
        end

        resolved_remotely = false
        accesses = begin
          previous_ui_level = Bundler.ui.level
          Bundler.ui.level = "warn"
          begin
            # force a remote resolution if intermediate gems are missing, or if platforms were added
            # (a gem's source variant would satisfy them locally, without its platform specific variants)
            if (added_platforms.any? && !local_only?) ||
               definition.instance_variable_get(:@locked_spec_with_missing_deps) ||
               definition.instance_variable_get(:@locked_spec_with_invalid_deps) ||
               definition.instance_variable_get(:@missing_lockfile_dep) ||
               definition.instance_variable_get(:@invalid_lockfile_dep)
              raise SolveFailure
            end

            # this is a horrible hack, to fix what I consider to be a Bundler bug.
            # basically, if you have multiple platform specific gems in your
            # lockfile, and that gem gets unlocked, Bundler will only search
            # locally to find them. But non-platform-local gems are _never_
            # installed locally. So just find the non-platform-local gems
            # in the lockfile (that we know are there from a prior remote
            # resolution), and add them to the locally installed spec list.
            definition.send(:source_map).locked_specs.each do |spec|
              next if spec.installable_on_platform?(Bundler.local_platform)

              spec.source.specs << spec
            end
            resolve_locally(definition)
            # a local resolution can only see the gems that are installed, so it can drop platforms
            # (like ruby) that remote gem variants would keep. the platforms should match the parent's
            parent_platforms = cache.parser(lockfile_definition[:parent]).platforms.map(&:to_s).sort
            raise SolveFailure unless local_only? || definition.platforms.map(&:to_s).sort == parent_platforms

            missing_checksums = fill_checksums(definition, lockfile_definition[:parent], cache)
            # fetch checksums that aren't available locally
            raise SolveFailure unless missing_checksums.empty? || local_only?
          rescue GemNotFound, SolveFailure
            raise if local_only?

            definition = orig_definition

            definition.resolve_remotely!
            resolved_remotely = true
            missing_checksums = fill_checksums(definition, lockfile_definition[:parent], cache)
          end
          if local_only? && !missing_checksums.empty?
            raise GemNotFound,
                  "Could not find checksums for #{missing_checksums.map(&:full_name).join(", ")} " \
                  "(for #{lockfile_definition[:lockfile].relative_path_from(Dir.pwd)}) locally. " \
                  "Run without `--local` to fetch them."
          end
          SharedHelpers.capture_filesystem_access do
            # a frozen bundle can't change its lockfile, and trying to just fails with a misleading
            # error from Bundler (like about updating Bundler itself). install what it locks, and
            # let the check afterwards report what's actually wrong with it
            next if Bundler.frozen_bundle?

            definition.instance_variable_set(:@resolved_bundler_version, unlocking_bundler) if unlocking_bundler

            # need to force it to _not_ preserve unknown sections, so that it
            # will overwrite the ruby version
            definition.instance_variable_set(:@unlocking_bundler, true)
            # not `lockfile=`, which may substitute the lockfile from BUNDLE_LOCKFILE
            definition.instance_variable_set(:@lockfile, lockfile_definition[:lockfile])
            definition.lock
          end
        ensure
          Bundler.ui.level = previous_ui_level
        end

        # if we're running `bundle install` or `bundle update`, and something is missing from
        # the secondary lockfile, install it.
        if install && (definition.missing_specs.any? || resolved_remotely)
          Bundler.with_default_lockfile(lockfile_definition[:lockfile]) do
            Installer.install(lockfile_definition[:gemfile].dirname, definition, {})
          end
        end

        accesses && !accesses.empty?
      end
    end

    reset!

    @recursive = false
    @prepare_block = nil
  end
end

if Bundler::Multilock.installing_plugin? && !Bundler::Multilock.loaded? && !Bundler.frozen_bundle?
  Bundler::Multilock::Preamble.inject
end

if Bundler::Multilock.cli_loaded?
  require_relative "multilock/ext/cli"

  # this is terrible, but we can't prepend into these modules because we only load
  # _inside_ of the CLI commands already running
  if Bundler::CLI.instance&.current_command_chain&.first == :check
    require_relative "multilock/check"
    at_exit do
      next unless $!.nil?
      next if $!.is_a?(SystemExit) && !$!.success?

      next if Bundler::Multilock::Check.run

      Bundler.ui.warn("You can attempt to fix by running `bundle install`")
      exit 1
    end
  end
  if Bundler::CLI.instance&.current_command_chain&.first == :lock
    at_exit do
      next unless $!.nil?
      next if $!.is_a?(SystemExit) && !$!.success?

      begin
        Bundler::Multilock.after_install_all(install: false)
      rescue Bundler::BundlerError => e
        # this is outside of Bundler's usual error handling
        Bundler.ui.error(e.message)
        exit e.status_code
      end
    end
  end
end
