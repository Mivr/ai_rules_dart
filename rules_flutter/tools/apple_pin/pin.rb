# frozen_string_literal: true

# The Apple pin step: what stock `pod install` computed for an app's `ios/Podfile`, as one JSON file.
#
#   ruby pin.rb --ios <app>/ios --out <model.json> --lock-out <Podfile.lock> --cache <dir> \
#     --pub-cache <dir> --flutter-root <dir>
#
# `bazel run //:apple_pin` runs it (tools/apple_pin/lib), in the pinned container or under Bundler with
# this directory's Gemfile.lock; it is not meant to be run by hand. It calls CocoaPods' own installer on
# the app's Podfile, exactly as `pod install` does (resolve, download, generate the Pods project, run the
# Podfile's hooks, integrate, write Podfile.lock), and then writes down what CocoaPods computed: per pod
# target its source, the files CocoaPods' file accessors matched, headers with their include paths,
# resources, binary frameworks with their slices, the generated module map, umbrella header and
# Info.plist texts, build settings and dependencies; per aggregate target what the app links and embeds;
# the Pods project's own settings. Nothing here reads a podspec, a Podfile or a Podfile.lock as text: every
# value comes from a CocoaPods object. docs/apple-model.md describes every field.
#
# The output depends on the gems (Gemfile.lock), not on the host: for a pod that comes from a path,
# CocoaPods hashes the podspec as JSON the `json` gem writes. Paths are written against named roots
# (`pods:`, `app:`, `pub:`, `flutter:`), and inside setting values as `${RDF_ROOT:<root>}`.
#
# Options:
#   --lock-out     where the text of the Podfile.lock CocoaPods generated goes (CocoaPods leaves an
#                  ios/Podfile.lock that means the same untouched, whatever its bytes)
#   --cache        archives hashed once per URL, git tags resolved once (the pin cache)
#   --pub-cache    the pub cache `flutter pub get` used (named root `pub:`)
#   --flutter-root the Flutter SDK of `ios/Flutter/Generated.xcconfig` (named root `flutter:`)
#   --verbose      CocoaPods' own output

require 'optparse'

options = {}
OptionParser.new do |parser|
  parser.on('--ios DIR')
  parser.on('--out FILE')
  parser.on('--lock-out FILE')
  parser.on('--cache DIR')
  parser.on('--pub-cache DIR')
  parser.on('--flutter-root DIR')
  parser.on('--verbose')
end.parse!(into: options)
%i[ios out lock-out cache].each { |key| abort("apple_pin: pin.rb needs --#{key}") unless options[key] }

# The gems are the pin's Gemfile.lock, and no other: another CocoaPods or `json` writes another model
# (docs/apple-model.md, "Who writes it"). The container and `bundle exec` both run under Bundler with a
# lock of these bytes; a `ruby` or `pod` from PATH does not.
PIN_LOCK = File.join(__dir__, 'Gemfile.lock')
unless defined?(Bundler) && Bundler.respond_to?(:default_lockfile) && Bundler.default_lockfile.file? &&
       Bundler.default_lockfile.binread == File.binread(PIN_LOCK)
  abort("apple_pin: pin.rb runs only under Bundler with #{PIN_LOCK} (the pin's container, or " \
        "`bundle exec` with BUNDLE_GEMFILE beside it); here the gems are #{defined?(Bundler) ? "Bundler's #{Bundler.default_lockfile}" : "Ruby's own, without Bundler"}")
end

require 'cocoapods'
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'shellwords'
require 'yaml'

locked_gems = Bundler::LockfileParser.new(File.read(PIN_LOCK)).specs.to_h { |s| [s.name, s.version.to_s] }
wrong_gems = Gem.loaded_specs.filter_map do |name, spec|
  "#{name} #{spec.version} (the lock has #{locked_gems[name]})" if locked_gems.key?(name) && locked_gems[name] != spec.version.to_s
end
%w[cocoapods json].each { |name| wrong_gems << "#{name} is not loaded" unless Gem.loaded_specs.key?(name) }
abort("apple_pin: the loaded gems are not those of #{PIN_LOCK}: #{wrong_gems.join(', ')}") unless wrong_gems.empty?
warn "apple_pin: CocoaPods #{Pod::VERSION} and json #{JSON::VERSION} as the pin's Gemfile.lock locks them " \
     "(#{Gem.loaded_specs['cocoapods'].full_gem_path}), Ruby #{RUBY_VERSION}, Bundler #{Bundler::VERSION}"

# The model's schema: a reader refuses a number it does not know. Fields added within a number are
# optional for every reader (docs/apple-model.md, "Schema").
SCHEMA = 1

# Archives fetched in parallel, beside CocoaPods' own downloads.
FETCH_THREADS = 8

ios_dir = Pathname(options[:ios]).realpath
out_path = File.expand_path(options[:out])
lock_out_path = File.expand_path(options[:'lock-out'])
app_dir = ios_dir.parent
pin_cache = Pathname(options[:cache])
FileUtils.mkdir_p(pin_cache)

ROOTS = [
  ['pods', (ios_dir + 'Pods').to_s],
  ['app', app_dir.to_s],
  ['pub', options[:'pub-cache'] && File.realpath(options[:'pub-cache'])],
  ['flutter', options[:'flutter-root'] && File.realpath(options[:'flutter-root'])],
].select { |_, dir| dir }.freeze

# A path as `<root name>:<relative path>`; `abs:` marks a machine-dependent path.
def rooted(path)
  real = File.exist?(path.to_s) ? File.realpath(path.to_s) : path.to_s
  ROOTS.each do |name, dir|
    return "#{name}:" if real == dir
    return "#{name}:#{real[(dir.length + 1)..]}" if real.start_with?(dir + '/')
  end
  "abs:#{real}"
end

# Keys sorted, paths inside strings written against the named roots.
def sorted(value)
  case value
  when Hash then value.map { |k, v| [k.to_s, sorted(v)] }.sort_by(&:first).to_h
  when Array then value.map { |v| sorted(v) }
  when Pathname, Symbol then sorted(value.to_s)
  when String then ROOTS.reduce(value) { |text, (name, dir)| text.gsub(dir + '/', "${RDF_ROOT:#{name}}/") }
  else value
  end
end

def run!(*cmd)
  out, status = Open3.capture2(*cmd)
  raise "#{cmd.join(' ')} failed" unless status.success?
  out
end

# ---------------------------------------------------------------------------
# Archive hashes. CocoaPods' downloader keeps no archive, so the hash of each file it fetches is taken
# while it has the file (after its own checksum check, before it unpacks), and remembered per URL in the
# pin cache. Only an archive CocoaPods did not fetch in this run (its pod cache had the pod, or the
# source is a git repository Bazel fetches as GitHub's archive of the commit) is downloaded here.

FETCHED = {}
# How each archive's hash was come by in this run, for the last line of the pin's output.
HASHED = Hash.new(0)
HASHED_LOCK = Mutex.new

module AppleModelRecordsDownloads
  private

  def verify_checksum(filename)
    super
    FETCHED[url.to_s] = { 'sha256' => Digest::SHA256.file(filename).hexdigest, 'size' => File.size(filename) }
  end
end
Pod::Downloader::Http # loads RemoteFile
Pod::Downloader::RemoteFile.prepend(AppleModelRecordsDownloads)

def memo_path(cache, url)
  cache + "#{Digest::SHA1.hexdigest(url)}.json"
end

# sha256 and size of what a URL serves: remembered, else what CocoaPods fetched, else downloaded.
def hashed_url(cache, url)
  memo = memo_path(cache, url)
  return JSON.parse(memo.read) if memo.exist?
  result = FETCHED[url]
  HASHED_LOCK.synchronize { HASHED[result ? :cocoapods : :fetched] += 1 }
  unless result
    tmp = cache + "#{Digest::SHA1.hexdigest(url)}.#{Thread.current.object_id}.part"
    run!('curl', '-fsSL', '--retry', '3', '-o', tmp.to_s, url)
    result = { 'sha256' => Digest::SHA256.file(tmp).hexdigest, 'size' => tmp.size }
    tmp.delete
  end
  part = cache + "#{Digest::SHA1.hexdigest(url)}.#{Thread.current.object_id}.json.part"
  part.write(JSON.generate(result))
  part.rename(memo)
  result
end

TARBALLS = %i[tgz tar tbz txz].freeze

def http_type(source)
  return source[:type].to_sym if source[:type]
  case source[:http]
  when /\.zip$/ then :zip
  when /\.(tgz|tar\.gz)$/ then :tgz
  when /\.tar$/ then :tar
  when /\.(tbz|tar\.bz2)$/ then :tbz
  when /\.(txz|tar\.xz)$/ then :txz
  when /\.dmg$/ then :dmg
  end
end

# The commit of a git tag or branch, resolved once and remembered, as CocoaPods' own download cache
# does per version.
def git_commit(cache, source)
  return source[:commit] if source[:commit]
  ref = source[:tag] || source[:branch]
  return nil unless ref
  memo = cache + "#{Digest::SHA1.hexdigest("#{source[:git]} #{ref}")}.commit"
  unless memo.exist?
    listed = run!('git', 'ls-remote', source[:git], "refs/tags/#{ref}", "refs/tags/#{ref}^{}", "refs/heads/#{ref}")
    lines = listed.lines.map(&:split)
    peeled = lines.find { |_, name| name.end_with?('^{}') }
    part = cache + "#{Digest::SHA1.hexdigest("#{source[:git]} #{ref}")}.#{Thread.current.object_id}.part"
    part.write((peeled || lines.first)&.first.to_s)
    part.rename(memo)
  end
  commit = memo.read.strip
  commit.empty? ? nil : commit
end

GITHUB = %r{\Ahttps://github\.com/([^/]+)/([^/]+?)(\.git)?/?\z}

# What Bazel has to fetch to get the tree CocoaPods' downloader produced.
def remote_source(cache, source)
  if source[:http]
    type = http_type(source)
    # cocoapods-downloader: a tarball is flattened unless the spec says no, a zip only when it says yes.
    flatten = source.key?(:flatten) ? source[:flatten] : TARBALLS.include?(type)
    { 'http' => source[:http], 'type' => type.to_s, 'flatten' => flatten ? true : false,
      'spec_sha256' => source[:sha256], 'spec_sha1' => source[:sha1] }.compact.merge(hashed_url(cache, source[:http]))
  elsif source[:git]
    commit = git_commit(cache, source)
    raise "no commit for #{source}" unless commit
    result = { 'git' => source[:git], 'tag' => source[:tag]&.to_s, 'branch' => source[:branch]&.to_s,
               'commit' => commit, 'submodules' => source[:submodules] ? true : nil }.compact
    if (m = source[:git].match(GITHUB)) && !source[:submodules]
      url = "https://github.com/#{m[1]}/#{m[2]}/archive/#{commit}.tar.gz"
      result.merge!('archive' => url, 'strip_prefix' => "#{m[2]}-#{commit}").merge!(hashed_url(cache, url))
    end
    result
  else
    { 'unsupported' => source.keys.map(&:to_s).sort }
  end
end

# The remote sources of all pods, resolved and hashed by a few threads at once; afterwards every
# `remote_source` call is answered from the pin cache.
def prefetch_sources(cache, sources)
  queue = Queue.new
  sources.uniq.each { |source| queue << source }
  errors = Queue.new
  Array.new([FETCH_THREADS, queue.size].min) do
    Thread.new do
      loop do
        source = begin
          queue.pop(true)
        rescue ThreadError
          break
        end
        begin
          remote_source(cache, source)
        rescue StandardError => e
          errors << e
        end
      end
    end
  end.each(&:join)
  raise errors.pop unless errors.empty?
end

# Settings per configuration name: what all share under "*", then what differs per name.
def settings_by_name(by_name)
  values = by_name.values
  return { '*' => values.first } if values.uniq.size <= 1
  return by_name unless values.all? { |v| v.is_a?(Hash) }
  common = values.first.select { |k, v| values.all? { |other| other.key?(k) && other[k] == v } }
  { '*' => common }.merge(by_name.transform_values { |v| v.reject { |k, _| common.key?(k) } })
end

# ---------------------------------------------------------------------------
# 1. CocoaPods installs, exactly as `pod install` does.

Dir.chdir(ios_dir)
config = Pod::Config.instance
Pod::UI.title_level = 0
config.silent = !options[:verbose]
# What there was before the install, so that a log shows a cold run as cold.
cached_pods = Dir.glob((config.cache_root + 'Pods/{Release,External}/*/*').to_s).size
repos = config.repos_dir.exist? ? config.repos_dir.children.map { |dir| dir.basename.to_s }.sort : []
warn "apple_pin: before the install: CocoaPods' download cache #{config.cache_root} holds #{cached_pods} pods, " \
     "its spec repos (#{config.repos_dir}) are #{repos.empty? ? 'none' : repos.join(', ')}, " \
     "ios/Pods #{(ios_dir + 'Pods').exist? ? 'exists' : 'does not exist'}, " \
     "and the pin cache #{pin_cache} remembers #{pin_cache.glob('*.json').size} archive hashes"
started = Time.now
installer = Pod::Installer.new(config.sandbox, config.podfile, config.lockfile)
installer.repo_update = false
installer.update = false
installer.install!
install_seconds = Time.now - started
# What CocoaPods generated, whatever ios/Podfile.lock holds: it does not rewrite a lock that means the same.
lock_text = installer.lockfile.to_yaml
File.write(lock_out_path, lock_text)

sandbox = config.sandbox
lockfile = installer.lockfile
project = installer.pods_project
project_targets = project ? project.targets.to_h { |t| [t.name, t] } : {}

remote = installer.pod_targets.reject { |pt| sandbox.local?(pt.pod_name) }.map { |pt| pt.root_spec.source }
prefetch_sources(pin_cache, remote)
fetch_seconds = Time.now - started - install_seconds

# ---------------------------------------------------------------------------
# 2. Pub packages behind local pods (`:path` into the pub cache).

pub_lock = YAML.safe_load((app_dir + 'pubspec.lock').read)['packages']
plugins_file = app_dir + '.flutter-plugins-dependencies'
plugins = plugins_file.exist? ? JSON.parse(plugins_file.read).dig('plugins', 'ios') || [] : []
pub_packages = plugins.to_h do |plugin|
  locked = pub_lock.fetch(plugin['name'])
  description = locked['description']
  entry = { 'version' => locked['version'], 'source' => locked['source'], 'dir' => rooted(plugin['path']) }
  if locked['source'] == 'hosted'
    entry['sha256'] = description['sha256']
    entry['archive'] = "#{description['url']}/api/archives/#{description['name']}-#{locked['version']}.tar.gz"
  end
  [plugin['name'], entry]
end

# ---------------------------------------------------------------------------
# 3. One entry per pod target.

def target_settings(native_target)
  return nil unless native_target
  settings_by_name(native_target.build_configurations.to_h { |c| [c.name, sorted(c.build_settings)] })
end

# The text of a file CocoaPods generated into the Pods directory, when it did.
def generated(path)
  path.exist? ? path.read : nil
end

pods = installer.pod_targets.sort_by(&:name).to_h do |pt|
  root = sandbox.pod_dir(pt.pod_name)
  local = sandbox.local?(pt.pod_name)
  rel = ->(path) { Pathname(path).relative_path_from(root).to_s }

  # Paths of the Pods project resolve the `.symlinks` of a local pod; these compare resolved paths.
  real_root = root.realpath
  inside = ->(path) { Pathname(path).exist? && Pathname(path).realpath.to_s.start_with?(real_root.to_s + '/') }
  rel_real = ->(path) { Pathname(path).realpath.relative_path_from(real_root).to_s }
  accessors = pt.file_accessors.select { |fa| fa.spec.library_specification? }
  consumers = accessors.map(&:spec_consumer)
  union = ->(&block) { accessors.flat_map(&block).uniq.map(&rel).sort }
  native = project_targets[pt.label]

  headers = union.call(&:headers)
  sources = union.call(&:source_files) - headers
  mapped = lambda do |by_accessor|
    by_accessor.select { |fa, _| accessors.include?(fa) }.values.flat_map do |mappings|
      mappings.flat_map { |dir, files| files.map { |file| [(dir + file.basename).to_s, rel.call(file)] } }
    end.sort.to_h
  end

  # Per-file compiler flags, as CocoaPods wrote them into the Pods project.
  flags = {}
  if native.respond_to?(:source_build_phase)
    native.source_build_phase.files.each do |build_file|
      value = build_file.settings && build_file.settings['COMPILER_FLAGS']
      next if value.nil? || value.empty? || build_file.file_ref.nil?
      path = build_file.file_ref.real_path
      # ARC is carried by `non_arc_sources`; what is left is the pod's own flags, as words.
      key = (Shellwords.split(value).uniq - ['-fno-objc-arc', '$(inherited)']).join(' ')
      (flags[key] ||= []) << rel_real.call(path) if !key.empty? && inside.call(path)
    end
  end

  if native.respond_to?(:source_build_phase)
    compiled = native.source_build_phase.files_references.map(&:real_path).select(&inside).map(&rel_real).sort
    warn "apple_pin: #{pt.name}: the Pods project compiles #{compiled.size} files, the file accessors list #{sources.size}" if compiled != sources
  end

  xcframeworks = pt.xcframeworks.values.flatten.uniq(&:path).sort_by { |x| x.path.to_s }.map do |xc|
    { 'path' => rel.call(xc.path),
      'slices' => xc.slices.sort_by(&:identifier).map do |slice|
        { 'identifier' => slice.identifier, 'platform' => slice.platform.name.to_s,
          'variant' => slice.platform_variant&.to_s, 'archs' => slice.supported_archs.sort,
          'path' => rel.call(slice.path), 'binary' => rel.call(slice.binary_path),
          'package' => slice.package_type.to_s, 'linkage' => slice.build_type.linkage.to_s }.compact
      end }
  end

  # CocoaPods' Info.plist of the pod's framework, and the one of each resource bundle beside it
  # (PodTargetInstaller names it `ResourceBundle-<bundle>-<framework plist>`).
  info_plist = pt.info_plist_path
  marked = ->(path) { (inside.call(path) ? rel_real.call(path) : rel.call(path)) + (Pathname(path).directory? ? '/' : '') }
  bundles = accessors.flat_map { |fa| fa.resource_bundles.to_a }.group_by(&:first).sort.to_h do |name, pairs|
    # What the bundle's target copies in the Pods project: CocoaPods has already dropped what lies
    # inside an asset catalog or a localization directory it lists as a whole.
    bundle_target = project_targets["#{pt.label}-#{name}"]
    paths = if bundle_target
              bundle_target.resources_build_phase.files_references.flat_map do |ref|
                ref.is_a?(Xcodeproj::Project::Object::PBXVariantGroup) ? ref.children.map(&:real_path) : [ref.real_path]
              end
            else
              pairs.flat_map(&:last)
            end
    [name, { 'files' => paths.uniq.map(&marked).sort, 'settings' => target_settings(bundle_target),
             'generated_info_plist' => generated(info_plist.dirname + "ResourceBundle-#{name}-#{info_plist.basename}") }.compact]
  end
  resources = accessors.flat_map(&:resources).uniq.map(&marked).sort
  privacy = (resources + bundles.values.flat_map { |b| b['files'] }).select { |f| f.end_with?('.xcprivacy') }.uniq

  spec = pt.root_spec
  attribute = ->(name) { consumers.flat_map { |c| Array(c.send(name)) }.uniq }
  merged = ->(name) { consumers.map { |c| c.send(name) }.reduce({}) { |a, b| a.merge(b) { |_, x, y| x == y ? x : "#{x} #{y}" } } }

  target_words = lambda do |target|
    next {} unless target
    common = target.build_configurations.map(&:build_settings).reduce { |a, b| a.select { |k, v| b[k] == v } }
    sorted(common.slice('GCC_PREPROCESSOR_DEFINITIONS', 'OTHER_CFLAGS', 'OTHER_SWIFT_FLAGS', 'SWIFT_ACTIVE_COMPILATION_CONDITIONS')
                 .transform_values { |v| (v.is_a?(Array) ? v : Shellwords.split(v.to_s)) - ['$(inherited)'] }.reject { |_, v| v.empty? })
  end
  words = ->(settings) { sorted(settings.transform_values { |v| Shellwords.split(v.to_s) - ['$(inherited)'] }) }

  source = if local
             { 'path' => rooted(root) }
           else
             remote_source(pin_cache, spec.source)
           end

  entry = {
    'version' => pt.version.to_s,
    'checksum' => lockfile.checksum(pt.pod_name),
    'source' => source,
    'specs' => pt.specs.map(&:name).sort,
    'subspecs' => { 'all' => spec.recursive_subspecs.reject(&:non_library_specification?).map(&:name).sort,
                    'default' => Array(spec.default_subspecs).map(&:to_s).sort },
    'platform' => { 'name' => pt.platform.name.to_s, 'deployment_target' => pt.platform.deployment_target.to_s },
    'build' => { 'should_build' => pt.should_build? ? true : false, 'linkage' => pt.build_as_dynamic? ? 'dynamic' : 'static',
                 'packaging' => pt.build_as_framework? ? 'framework' : 'library', 'static_framework' => spec.static_framework ? true : false,
                 'uses_swift' => pt.uses_swift? ? true : false, 'swift_version' => pt.uses_swift? ? pt.swift_version.to_s : nil,
                 'swift_versions' => spec.swift_versions.map(&:to_s), 'module_name' => pt.product_module_name,
                 'product_name' => pt.product_name, 'defines_module' => pt.defines_module? }.compact,
    'sources' => sources,
    'non_arc_sources' => union.call(&:non_arc_source_files),
    'compiler_flags_by_file' => flags.sort.to_h { |flag, files| [flag, files.sort] },
    'headers' => { 'all' => headers,
                   'public' => mapped.call(pt.public_header_mappings_by_file_accessor),
                   'mapped' => mapped.call(pt.header_mappings_by_file_accessor),
                   'private' => union.call(&:private_headers), 'project' => union.call(&:project_headers) },
    'header_dir' => attribute.call(:header_dir).first,
    'header_mappings_dir' => attribute.call(:header_mappings_dir).first,
    'module_map' => accessors.map(&:module_map).compact.map(&rel).first,
    'generated_module_map' => (pt.module_map_path.exist? && !pt.module_map_path.to_s.start_with?(root.to_s) ? pt.module_map_path.read : nil),
    'generated_umbrella_header' => generated(pt.umbrella_header_path),
    'generated_info_plist' => generated(info_plist),
    'prefix_header_contents' => attribute.call(:prefix_header_contents).join("\n").then { |s| s.empty? ? nil : s },
    'generated_prefix_header' => generated(pt.prefix_header_path),
    'prefix_header_file' => union.call { |fa| Array(fa.prefix_header) }.first,
    'resources' => resources,
    'resource_bundles' => bundles,
    'privacy_manifests' => privacy,
    'vendored' => { 'xcframeworks' => xcframeworks,
                    'static_frameworks' => union.call(&:vendored_static_frameworks).reject { |f| f.end_with?('.xcframework') },
                    'dynamic_frameworks' => union.call(&:vendored_dynamic_frameworks).reject { |f| f.end_with?('.xcframework') },
                    'static_libraries' => union.call(&:vendored_static_libraries),
                    'dynamic_libraries' => union.call(&:vendored_dynamic_libraries) },
    'frameworks' => attribute.call(:frameworks).sort,
    'weak_frameworks' => attribute.call(:weak_frameworks).sort,
    'libraries' => attribute.call(:libraries).sort,
    'compiler_flags' => attribute.call(:compiler_flags).flat_map { |flag| Shellwords.split(flag) },
    'requires_arc' => attribute.call(:requires_arc).map { |v| v.is_a?(Array) ? 'patterns' : v }.uniq,
    'pod_target_xcconfig' => sorted(merged.call(:pod_target_xcconfig)),
    'user_target_xcconfig' => sorted(merged.call(:user_target_xcconfig)),
    # The pod author's own settings, split into words by Ruby's shell rules; `${PODS_ROOT}` and the like stay.
    # `target` is what the Pods project sets on the pod's target, which is where a Podfile's post_install writes.
    'flags' => { 'pod' => words.call(merged.call(:pod_target_xcconfig)), 'user' => words.call(merged.call(:user_target_xcconfig)),
                 'target' => target_words.call(native) },
    'xcconfig' => settings_by_name(pt.build_settings.to_h { |name, settings| [name.to_s, sorted(settings.xcconfig.to_hash)] }),
    'build_settings' => target_settings(native),
    'dependencies' => pt.dependent_targets.map(&:name).sort,
    'features' => {
      'prepare_command' => spec.prepare_command,
      'script_phases' => pt.script_phases.map { |phase| sorted(phase) },
      'on_demand_resources' => accessors.any? { |fa| !fa.on_demand_resources.empty? },
      'subspec_count' => spec.recursive_subspecs.count(&:library_specification?),
      'test_specs' => spec.recursive_subspecs.select(&:test_specification?).map(&:name).sort,
      'app_specs' => spec.recursive_subspecs.select(&:app_specification?).map(&:name).sort,
      'info_plist' => !merged.call(:info_plist).empty?,
      'deprecated' => spec.deprecated? || !spec.deprecated_in_favor_of.nil? ? true : false,
    },
  }
  [pt.name, entry.compact]
end

# ---------------------------------------------------------------------------
# 4. What each user target (the app, its tests) links, embeds and copies.

aggregates = installer.aggregate_targets.sort_by(&:name).to_h do |at|
  configs = at.user_build_configurations.keys.sort
  by_config = lambda do |paths_by_config, &block|
    settings_by_name(configs.to_h { |c| [c, (paths_by_config[c] || []).map(&block).sort] })
  end
  [at.name, {
    'user_targets' => at.user_targets.map(&:name).sort,
    'platform' => { 'name' => at.platform.name.to_s, 'deployment_target' => at.platform.deployment_target.to_s },
    'linkage' => at.build_as_dynamic? ? 'dynamic' : 'static',
    'packaging' => at.build_as_framework? ? 'framework' : 'library',
    'pods' => settings_by_name(configs.to_h { |c| [c, at.pod_targets_for_build_configuration(c).map(&:name).sort] }),
    'xcconfig' => settings_by_name(configs.to_h { |c| [c, sorted(at.build_settings(c).xcconfig.to_hash)] }),
    'embed_frameworks' => by_config.call(at.framework_paths_by_config) { |p| p.source_path.to_s },
    'copy_resources' => settings_by_name(configs.to_h { |c| [c, (at.resource_paths_by_config[c] || []).sort] }),
    'build_settings' => target_settings(project_targets[at.label]),
  }]
end

model = {
  'schema' => SCHEMA,
  'tools' => { 'cocoapods' => Pod::VERSION },
  'podfile' => {
    'checksum' => lockfile.internal_data['PODFILE CHECKSUM'],
    'lock_sha256' => Digest::SHA256.hexdigest(lock_text),
    'installation_options' => sorted(config.podfile.installation_options.to_h),
    'spec_repos' => sorted(lockfile.internal_data['SPEC REPOS'] || {}),
  },
  'pub_packages' => sorted(pub_packages),
  'pods' => pods,
  'aggregate_targets' => aggregates,
  # What the Pods project sets for every target of it, per configuration: CocoaPods'
  # POD_CONFIGURATION_<NAME>=1, its default C standard. Xcode adds these to each pod's own settings.
  'pods_project' => {
    'build_settings' => settings_by_name(
      installer.pods_project.build_configurations.to_h { |c| [c.name, sorted(c.build_settings)] }
    ),
  },
}

text = JSON.pretty_generate(sorted(model)) + "\n"
File.write(out_path, text)
warn format('apple_pin: %d pod targets, %d bytes; CocoaPods %.1f s, archives %.1f s (hashed from CocoaPods\' download %d, ' \
            'downloaded %d, the rest remembered), total %.1f s',
            pods.size, text.bytesize, install_seconds, fetch_seconds, HASHED[:cocoapods], HASHED[:fetched], Time.now - started)
warn "apple_pin: this run wrote #{out_path} (sha256 #{Digest::SHA256.hexdigest(text)}) and #{lock_out_path}, " \
     "the Podfile.lock CocoaPods generated (sha256 #{Digest::SHA256.hexdigest(lock_text)})"
