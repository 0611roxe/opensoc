#!/usr/bin/env bash
# First-IP walkthrough. Only edit the workspace copy of the project.
set -euo pipefail
example=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$example/../.."
workspace="first_ip_${BASHPID}"
make soc-workspace SOCGEN_INPUTS="$example" SOCGEN_WORKSPACE="$workspace"
cd "build/workspaces/$workspace"

project=soc/projects/demo.yaml
ruby tools/socgen/socgen.rb list-ip
ruby tools/socgen/socgen.rb add --project "$project" --type scratch_regs --name regs1
ruby -ryaml - "$project" <<'RUBY'
require './tools/socgen/lib/catalog/catalog_loader'
require './tools/socgen/lib/catalog/source_bundle_loader'
require './tools/socgen/lib/catalog/software_provider_registry'
require './tools/socgen/lib/providers/targets/default_registry'

project = YAML.safe_load_file(ARGV.fetch(0))
devices = project.fetch('peripherals')
raise 'original instance missing' unless devices.dig('regs0', 'type') == 'scratch_regs'
added = devices.fetch('regs1')
expected = { 'type' => 'scratch_regs', 'protocol' => 'apb4', 'island' => 'apb_sys',
             'size' => 4096, 'address' => 'locked_auto', 'irq' => 'none', 'access' => ['core'] }
raise 'unexpected instance settings' unless added.slice(*expected.keys) == expected
puts YAML.dump('peripherals' => devices)

entries = SocgenCatalogLoader.load_directory('soc/catalog')
bundles = SocgenSourceBundleLoader.load('soc/source_bundles.yaml', root: Dir.pwd)
SocgenSourceBundleLoader.validate_catalog!(entries, bundles)
SocgenSoftwareProviderRegistry.validate_catalog!(entries)
entry = entries.fetch(added.fetch('type'))
implementation = entry.fetch('implementation')
binding = implementation.fetch('adapter_contract')
SocgenProviders::DefaultRegistry.build.fetch(binding.fetch('adapter'), abi: binding.fetch('abi'))
variant = SocgenCatalogImplementation.select(entry)
manifest = SocgenSourceBundleLoader.manifest(bundles, variant.fetch('source_bundle'))
software = SocgenSoftwareProviderRegistry.fetch(implementation.fetch('software_adapter'))
paths = YAML.safe_load_file(manifest).fetch('sources') + software.fetch('headers') + software.fetch('sources')
paths.each { |path| abort "missing example input: #{path}" unless File.file?(path) }
puts "FIRST_IP_BINDINGS_PASS adapter=#{binding.fetch('adapter')} inputs=#{paths.length}"
RUBY
printf 'FIRST_IP_PASS project=%s/%s\n' "$PWD" "$project"
