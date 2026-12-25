#!/usr/bin/env ruby
# frozen_string_literal: true

# olm의 클러스터 목록(02-components/olm/appset/*-values.yaml의 global.cluster) 검사. 의존성: ruby(표준 라이브러리)
# 파일 이름은 자유다. 다른 컴포넌트는 규칙이 달라 검사하지 않는다.
# 클러스터가 Argo CD에 등록되어 있는지는 알 수 없으므로 이름 오타는 찾지 못한다.
# 사용법: ruby scripts/validate-olm-values.rb [repo 경로]
require 'date'
require 'yaml'

CLUSTERS_DIR = '02-components/olm/appset'
# Application 이름에 들어가므로 소문자, 숫자, -만 허용한다.
CLUSTER_NAME = /\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/.freeze

Dir.chdir(ARGV[0] || File.expand_path('..', __dir__))
errors = []
clusters = Hash.new { |h, k| h[k] = [] }

files = Dir.glob("#{CLUSTERS_DIR}/*-values.yaml").sort
errors << "#{CLUSTERS_DIR}: no *-values.yaml files (the cluster list is empty)" if files.empty?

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
    clusters[cluster] << file
  end
end

clusters.each do |cluster, paths|
  errors << "global.cluster #{cluster.inspect} is used by more than one file: #{paths.join(', ')}" if paths.size > 1
end

# 다른 컴포넌트처럼 릴리스 디렉터리에 파일을 두는 실수. 읽지 않으므로 여기서 알린다.
Dir.glob('02-components/olm/{olm-crds,olm}/*-values.yaml').sort.each do |file|
  errors << "#{file}: not used, put cluster values only in #{CLUSTERS_DIR}"
end

if errors.empty?
  puts "validate-olm-values: OK (#{clusters.keys.sort.join(', ')})"
else
  errors.each { |e| warn "ERROR: #{e}" }
  exit 1
end
