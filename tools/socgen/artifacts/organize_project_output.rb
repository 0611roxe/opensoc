#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'pathname'
require 'yaml'

ROOT = File.expand_path('../../..', __dir__)

out = File.expand_path(ARGV.fetch(0))
project = ARGV.fetch(1, '')
build_root = File.realpath(File.join(ROOT, 'build'))
abort 'project output must be below build/' unless out.start_with?("#{build_root}/")
source = File.expand_path(ARGV.fetch(2, File.join(out, 'generated')))
abort "missing generated output: #{source}" unless File.directory?(source)
abort 'project output is already organized' if File.exist?(File.join(out, 'audit', 'layout.tsv'))

categories = %w[rtl software filelists config contracts audit]
categories.each { |name| FileUtils.mkdir_p(File.join(out, name)) }
staging = File.join(out, '.generated_layout_staging')
abort 'staging path already exists' if File.exist?(staging)
if source == File.join(out, 'generated')
  FileUtils.mv(source, staging)
else
  FileUtils.cp_r(source, staging)
end

def category_for(path, inner: false)
  name = File.basename(path)
  return 'filelists' if name.end_with?('.f')
  if inner
    return 'rtl' if name.match?(/\.(sv|v|svh|vh)\z/)
    return 'software' if name.match?(/\.(c|h|ld|ldh|dtsi)\z/)
    return 'contracts'
  end
  return 'config' if %w[project.yaml normalized.yaml resolved_config.yaml resolved_ir.yaml].include?(name)
  return 'audit' if name.match?(/\A(?:lock|allocation_lock|project_resolution|project_manifest|publish_report|source_manifest|manifest)\./) ||
                     %w[replay.sh generated.publish.lock].include?(name)
  return 'contracts' if name.end_with?('.yaml', '.json', '.csv', '.tsv', '.md')
  'audit'
end

def public_contents(category, name, contents, out, original)
  if category == 'filelists'
    # Interpret paths at their original root before moving them. Include
    # directories need the same relocation as source files, including a bare
    # "generated" directory declared by an implementation configuration.
    contents.lines.map do |line|
      value = line.strip
      next line if value.empty? || value.start_with?('#', '//', '+define+', '-d ')

      prefix = ['+incdir+', '-i ', '-f '].find { |option| value.start_with?(option) } || ''
      path = File.expand_path(value.delete_prefix(prefix), original)
      generated = File.join(original, 'generated')
      relocated = if path == generated
                    File.join(out, 'rtl')
                  elsif path.start_with?("#{generated}/")
                    relative = path.delete_prefix("#{generated}/")
                    File.join(out, category_for(relative, inner: true), relative)
                  elsif path.start_with?("#{original}/")
                    relative = path.delete_prefix("#{original}/")
                    File.join(out, category_for(relative), relative)
                  else
                    path
                  end
      "#{prefix}#{Pathname.new(relocated).relative_path_from(Pathname.new(out))}\n"
    end.join
  elsif category == 'contracts' && name == 'simulation_contract.yaml'
    contents = contents.gsub('simulation_file: generated/', 'simulation_file: rtl/')
    contents = contents.gsub('build_contract: generated/', 'build_contract: contracts/')
    contents.gsub(/^(\s+)(design|verilator|xsim):\s*([^\s]+\.f)$/, '\\1\\2: filelists/\\3')
  elsif category == 'config' && name == 'resolved_ir.yaml'
    filelists = YAML.safe_load(contents).fetch('filelists')
    relocated = contents.gsub(/generated\/([^\s#]+)/) do
      artifact = Regexp.last_match(1)
      folder = if artifact.match?(/\.(sv|v|svh|vh)\z/)
                 'rtl'
               elsif artifact.match?(/\.(c|h|ld|ldh|dtsi)\z/)
                 'software'
               elsif artifact.end_with?('.f')
                 'filelists'
               else
                 'contracts'
               end
      "#{folder}/#{artifact}"
    end
    document = YAML.safe_load(relocated)
    # Embedded filelists must use the same root as the published .f files,
    # including upstream sources and bare generated include directories.
    document['filelists'] = filelists.transform_values do |filelist|
      public_contents('filelists', '', filelist, out, original)
    end
    YAML.dump(document)
  else
    contents
  end
end

rows = [['source', 'source_path', 'category', 'path', 'sha256']]
move_file = lambda do |path, category, relative|
  destination = File.join(out, category, relative)
  FileUtils.mkdir_p(File.dirname(destination))
  abort "layout destination collision: #{destination}" if File.exist?(destination)
  contents = File.binread(path)
  contents = public_contents(category, relative, contents, out, source)
  File.binwrite(destination, contents)
  FileUtils.rm(path)
  digest = Digest::SHA256.file(destination).hexdigest
  rows << [source, relative, category, destination.delete_prefix("#{out}/"), digest]
end

Dir.children(staging).sort.each do |name|
  path = File.join(staging, name)
  if name == 'generated' && File.directory?(path)
    Dir.children(path).sort.each do |inner_name|
      inner_path = File.join(path, inner_name)
      abort "nested generated directory is unsupported: #{inner_path}" if File.directory?(inner_path)
      move_file.call(inner_path, category_for(inner_path, inner: true), inner_name)
    end
    next
  end
  abort "unexpected generated directory: #{path}" if File.directory?(path)
  move_file.call(path, category_for(path), name)
end

FileUtils.rm_rf(staging)

# Keep operational logs with the audit records. The root remains a concise
# summary surface: PASS, result.tsv and README only.
%w[generate.log lock.log verify.log runner.log generated.publish.lock].each do |name|
  path = File.join(out, name)
  next unless File.file?(path)
  destination = File.join(out, 'audit', name)
  FileUtils.mv(path, destination)
end

layout = File.join(out, 'audit', 'layout.tsv')
File.write(layout, rows.map { |row| row.join("\t") }.join("\n") + "\n")
File.write(File.join(out, 'audit', 'layout_version'), "1\n")
File.write(File.join(out, 'README.md'), <<~TEXT)
  # OpenSoC 工程仿真结果

  输入项目为 `#{Pathname.new(project).expand_path.relative_path_from(Pathname.new(ROOT))}`。
  运行状态见 `result.tsv`，仿真和固件日志见 [simulation/](simulation/)。

  | 目录 | 用途 |
  | --- | --- |
  | `config/` | 工程配置和解析后的中间表示 |
  | `contracts/` | 地址、中断、时钟复位、接口和仿真约定 |
  | `rtl/` | 生成的顶层和连接代码 |
  | `filelists/` | 仿真与综合源文件表，路径相对于本运行目录 |
  | `software/` | 生成的驱动、头文件、链接脚本和设备树 |
  | `audit/` | 输入摘要、分配锁、生成记录和文件位置 |

  重新编译时还需要工作区里由文件表引用的外部 RTL。
  `audit/lock.yaml` 和 `audit/manifest.tsv` 记录生成阶段的路径与摘要。
  文件整理后的实际路径见 `audit/layout.tsv`。
TEXT
File.write(File.join(out, 'simulation', 'README.md'), <<~TEXT)
  # OpenSoC 仿真工作目录

  先检查 `result.tsv` 和 `run.log`，再按需查看构建过程。

  - `firmware/` 保存 ELF、存储镜像、链接映射和固件清单。
  - `build_result.tsv`、`BUILD_PASS` 和 `PASS` 记录构建和运行结果。
  - 编译日志按仿真器分别生成，Verilator 提供 `lint.log`，XSim 提供 `xvlog.log` 和 `xelab.log`。
  - `obj/` 或 `xsim.dir/` 保存可重新构建的编译对象。
TEXT

puts "SOCGEN_PROJECT_OUTPUT_ORGANIZED out=#{out} files=#{rows.length - 1}"
