#!/usr/bin/env ruby
# frozen_string_literal: true

# 02-installs/<component>/가 있는 컴포넌트의 values 파일 검사. 의존성: ruby(표준 라이브러리)
#   02-installs/<component>/*-values.yaml  클러스터 목록(global.cluster)과 클러스터별 chart 버전(versions). 파일 이름은 자유다.
#   releases  02-installs/<component>/values.yaml에 releases 키가 있는 컴포넌트(argo)는 클러스터 파일마다 설치할 릴리스 목록을 적는다.
#   03-components/<component>/<release>/<cluster>-values.yaml  선택. 파일 이름이 클러스터 이름이 아니면 읽히지 않고 기본값으로 설치되므로 여기서 막는다.
#   Chart.yaml이 없는 02-installs/<component>(karpenter)는 클러스터 목록만 있다. global.cluster 외의 키, values.yaml, templates/는 읽히지 않으므로 막는다.
#   이 컴포넌트는 모든 릴리스에 <cluster>-values.yaml이 필수다.
# 02-installs에 없는 컴포넌트는 규칙이 달라 검사하지 않는다.
# 클러스터가 Argo CD에 등록되어 있는지는 알 수 없으므로 02-installs의 global.cluster 오타는 찾지 못한다.
# 사용법: ruby scripts/validate-appset-values.rb [repo 경로]
require 'date'
require 'yaml'

# Application 이름에 들어가므로 소문자, 숫자, -만 허용한다.
CLUSTER_NAME = /\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/.freeze

Dir.chdir(ARGV[0] || File.expand_path('..', __dir__))
@errors = []

# 파일 하나를 YAML mapping으로 읽는다. 읽을 수 없으면 에러를 남기고 nil을 돌려준다.
def load_mapping(file)
  text = File.read(file, encoding: 'UTF-8')
  doc_count = YAML.parse_stream(text).children.size
  values = YAML.safe_load(text, permitted_classes: [Date, Time], aliases: true)
  return values || {} if doc_count <= 1 && (values.nil? || values == false || values.is_a?(Hash))

  @errors << "#{file}: must be a single YAML mapping"
  nil
rescue StandardError, Psych::SyntaxError => e
  @errors << "#{file}: invalid YAML: #{e.message}"
  nil
end

# 클러스터 파일에 올 수 있는 최상위 키.
def allowed_keys(chart, selectable)
  return %w[global] unless chart

  selectable ? %w[global releases versions] : %w[global versions]
end

# global.cluster를 검사하고 돌려준다. 쓸 수 없으면 에러를 남기고 nil을 돌려준다.
def cluster_name(file, global)
  cluster = global.is_a?(Hash) ? global['cluster'] : nil
  if cluster.nil? || cluster == ''
    @errors << "#{file}: global.cluster is missing or empty"
  elsif !cluster.is_a?(String) || !cluster.match?(CLUSTER_NAME)
    @errors << "#{file}: global.cluster must be a cluster name (lowercase letters, digits, '-'), got #{cluster.inspect}"
  else
    return cluster
  end
  nil
end

def check_global_keys(file, global)
  return unless global.is_a?(Hash)

  (global.keys - ['cluster']).each { |k| @errors << "#{file}: unknown key global.#{k} (chart versions go in versions.<release>)" }
end

# versions는 선택이다. 있으면 버전을 고정하는 릴리스와 문자열 값만 적는다.
def check_versions(file, versions, default_versions)
  return if versions.nil?

  unless versions.is_a?(Hash)
    @errors << "#{file}: versions must be a mapping"
    return
  end
  versions.each do |release, version|
    @errors << "#{file}: versions.#{release} is not a versioned release (#{default_versions.keys.join(', ')})" unless default_versions.key?(release)
    @errors << "#{file}: versions.#{release} must be a non-empty string" unless version.is_a?(String) && !version.empty?
  end
end

# 02-installs/<component>/*-values.yaml을 검사하고 클러스터 이름 목록을 돌려준다.
def cluster_list(appset_dir, component_dir, defaults, chart)
  default_versions = defaults['versions'] || {}
  selectable = defaults.key?('releases')
  allowed = allowed_keys(chart, selectable)
  clusters = Hash.new { |h, k| h[k] = [] }
  files = Dir.glob("#{appset_dir}/*-values.yaml").sort
  @errors << "#{appset_dir}: no *-values.yaml files (the cluster list is empty)" if files.empty?

  files.each do |file|
    values = load_mapping(file)
    next unless values

    (values.keys - allowed).each { |k| @errors << "#{file}: unknown key #{k.inspect} (only #{allowed.join(', ')})" }
    check_releases(file, values['releases'], component_dir, default_versions) if selectable

    cluster = cluster_name(file, values['global'])
    clusters[cluster] << file if cluster
    check_global_keys(file, values['global'])
    check_versions(file, values['versions'], default_versions) if chart
  end

  clusters.each do |cluster, paths|
    @errors << "global.cluster #{cluster.inspect} is used by more than one file: #{paths.join(', ')}" if paths.size > 1
  end
  clusters.keys.sort
end

# releases는 필수다. 빈 목록은 아무것도 설치하지 않는다는 뜻이다.
def check_releases(file, releases, component_dir, default_versions)
  unless releases.is_a?(Array)
    @errors << "#{file}: releases is required and must be a list"
    return
  end
  releases.each do |release|
    if !default_versions.key?(release)
      @errors << "#{file}: unknown release #{release.inspect} in releases (#{default_versions.keys.join(', ')})"
    elsif !File.file?("#{component_dir}/#{release}/values.yaml")
      @errors << "#{component_dir}/#{release}/values.yaml: required for releases, but missing"
    end
  end
  @errors << "#{file}: releases has duplicates" if releases.uniq.size != releases.size
end

def check_release_dir(dir, clusters, hub_only)
  files = Dir.children(dir).select { |f| File.file?("#{dir}/#{f}") }.sort
  kustomize = files.include?('kustomization.yaml')
  unless kustomize || files.include?('values.yaml') || files.include?('Chart.yaml')
    @errors << "#{dir}: not a release directory (no values.yaml, Chart.yaml or kustomization.yaml). Check the directory name"
  end

  files.each do |name|
    next if %w[Chart.yaml Chart.lock kustomization.yaml].include?(name)
    next unless name =~ /\.ya?ml\z/i || name.include?('values')

    file = "#{dir}/#{name}"
    if kustomize
      @errors << "#{file}: not used, this release is built with kustomize"
      next
    end
    cluster = name[/\A(.+)-values\.yaml\z/, 1]
    if hub_only && name != 'values.yaml'
      @errors << "#{file}: not used, this release is hub only and reads values.yaml"
      next
    end
    unless name == 'values.yaml' || clusters.include?(cluster)
      @errors << "#{file}: not used. Use values.yaml or <cluster>-values.yaml (clusters: #{clusters.join(', ')})"
      next
    end
    global = load_mapping(file)&.fetch('global', nil)
    if global.is_a?(Hash) && global.key?('cluster')
      @errors << "#{file}: remove global.cluster (the cluster comes from 02-installs/ and the file name)"
    end
    if global.is_a?(Hash) && global.key?('version')
      @errors << "#{file}: global.version is not used, set versions.<release> in 02-installs/"
    end
  end
end

appsets = Dir.glob('02-installs/*/').sort.map { |d| d.chomp('/') }
@errors << '02-installs/*: no component directory found' if appsets.empty?

summary = appsets.map do |appset_dir|
  component_dir = "03-components/#{File.basename(appset_dir)}"
  chart = File.file?("#{appset_dir}/Chart.yaml")
  unless chart
    %w[values.yaml templates].each do |name|
      path = "#{appset_dir}/#{name}"
      @errors << "#{path}: not used without #{appset_dir}/Chart.yaml" if File.exist?(path)
    end
  end
  defaults = chart ? load_mapping("#{appset_dir}/values.yaml") || {} : {}
  clusters = cluster_list(appset_dir, component_dir, defaults, chart)
  hub_only = Array(defaults['hubOnlyReleases'])

  Dir.glob("#{component_dir}/*/").sort.each do |d|
    dir = d.chomp('/')
    check_release_dir(dir, clusters, hub_only.include?(File.basename(dir)))
  end

  # 클러스터별 파일이 없으면 설치하면 안 되는 릴리스 (02-installs/<component>/values.yaml의 requiredClusterValues).
  # Chart.yaml이 없는 컴포넌트는 모든 릴리스가 해당한다.
  required = chart ? Array(defaults['requiredClusterValues']) : Dir.glob("#{component_dir}/*/").map { |d| File.basename(d) }
  required.product(clusters).each do |release, cluster|
    file = "#{component_dir}/#{release}/#{cluster}-values.yaml"
    @errors << "#{file}: required for this release, but missing" unless File.file?(file)
  end

  "#{File.basename(component_dir)}: #{clusters.join(', ')}"
end

if @errors.empty?
  puts "validate-appset-values: OK (#{summary.join('; ')})"
else
  @errors.each { |e| warn "ERROR: #{e}" }
  exit 1
end
