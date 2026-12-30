#!/usr/bin/env ruby
# frozen_string_literal: true

# Stable CLI dispatcher for project commands and lower-level compiler flags.
# Project command handling lives in lib/cli/project.rb.
PROJECT_COMMANDS = %w[
  init configure list-ip add add-alias remove-alias enable disable set validate resolve diff lock generate verify
  build run preset inspect graph explain doctor
].freeze

if ARGV.empty? || %w[-h --help help].include?(ARGV.first) || PROJECT_COMMANDS.include?(ARGV.first.to_s)
  require_relative 'lib/cli/project'
else
  require_relative 'lib/compiler/generator_application'
end
