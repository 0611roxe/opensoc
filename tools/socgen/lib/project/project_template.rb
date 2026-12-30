# frozen_string_literal: true

require_relative 'platform_profile_loader'
require_relative 'project_schema_validator'

# Dispatch a registered platform recipe. No concrete Core or IP is selected here.
module SocgenProjectTemplate
  module_function

  def build(root:, name:, profile:, provider:, options: {}, platform: SocgenPlatformProfileLoader.single_profile(root))
    root = File.realpath(root)
    policy = SocgenPlatformProfileLoader.load(File.join(root, 'soc/platform_profiles'), platform)
    recipe = policy['project_template']
    fail_template("platform #{platform} has no initialization recipe") unless recipe
    path = File.realpath(File.join(root, recipe.fetch('emitter')))
    fail_template('platform recipe escapes repository') unless path.start_with?("#{root}/")
    require path
    builder = recipe.fetch('module').split('::').reduce(Object) { |scope, part| scope.const_get(part, false) }
    project = builder.build(root: root, name: name, profile: profile, provider: provider, options: options)
    SocgenProjectSchemaValidator.validate(project)
    fail_template('platform recipe changed the requested identity') unless
      project['name'] == name && project['platform_profile'] == platform && project.dig('cpu', 'provider') == provider
    project
  rescue Errno::ENOENT, NameError => error
    fail_template("platform recipe cannot be loaded: #{error.message}")
  end

  def fail_template(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E423', context: 'project initialization')
  end
end
