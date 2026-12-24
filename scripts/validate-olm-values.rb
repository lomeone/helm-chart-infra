#!/usr/bin/env ruby
# frozen_string_literal: true

# olm values 파일(02-components/olm/{olm-crds,olm}/*-values.yaml)의 global.cluster 검사. 의존성: ruby(표준 라이브러리)
# ApplicationSet은 파일 이름이 아니라 global.cluster로 클러스터를 판별한다. olm 쪽 값이 없거나 틀리면
# Argo CD가 에러 없이 그 파일을 무시하므로 머지 전에 여기서 막는다. 다른 컴포넌트는 규칙이 달라 검사하지 않는다.
# 사용법: ruby scripts/validate-olm-values.rb [repo 경로]
require 'date'
require 'yaml'

# 02-components/olm/appset/templates/applicationset.yaml의 release 목록과 같아야 한다.
RELEASES = %w[olm-crds olm].freeze
# Application 이름에 들어가므로 소문자, 숫자, -만 허용한다.
CLUSTER_NAME = /\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/.freeze

Dir.chdir(ARGV[0] || File.expand_path('..', __dir__))
errors = []

# release => { cluster => [파일, ...] }
clusters = RELEASES.to_h do |release|
  dir = "02-components/olm/#{release}"
  files = Dir.glob("#{dir}/*-values.yaml").sort
  errors << "#{dir}: no *-values.yaml files (OLM would not be deployed to any cluster)" if files.empty?

  found = Hash.new { |h, k| h[k] = [] }
  files.each do |file|
    begin
      text = File.read(file, encoding: 'UTF-8')
      doc_count = YAML.parse_stream(text).children.size
      values = YAML.safe_load(text, permitted_classes: [Date, Time], aliases: true)
    rescue StandardError, Psych::SyntaxError => e
      errors << "#{file}: invalid YAML: #{e.message}"
      next
    end

    if doc_count > 1 || !(values.nil? || values == false || values.is_a?(Hash))
      errors << "#{file}: must be a single YAML mapping"
      next
    end

    global = values ? values['global'] : nil
    cluster = global.is_a?(Hash) ? global['cluster'] : nil
    if cluster.nil? || cluster == ''
      errors << "#{file}: global.cluster is missing or empty"
    elsif !cluster.is_a?(String) || !cluster.match?(CLUSTER_NAME)
      errors << "#{file}: global.cluster must be a cluster name (lowercase letters, digits, '-'), got #{cluster.inspect}"
    else
      found[cluster] << file
    end
  end

  found.each do |cluster, paths|
    errors << "#{dir}: global.cluster #{cluster.inspect} is used by more than one file: #{paths.join(', ')}" if paths.size > 1
  end
  [release, found]
end

all = clusters.values.flat_map(&:keys).uniq.sort
RELEASES.each do |release|
  (all - clusters[release].keys).each do |cluster|
    others = clusters.values.flat_map { |found| found.fetch(cluster, []) }
    errors << "02-components/olm/#{release}: no values file for cluster #{cluster.inspect} (found only in #{others.join(', ')})"
  end
end

if errors.empty?
  puts "validate-olm-values: OK (#{all.join(', ')})"
else
  errors.each { |e| warn "ERROR: #{e}" }
  exit 1
end
