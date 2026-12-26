# frozen_string_literal: true

require "spec_helper"
require "rbs"

RSpec.describe "Execution environment contracts" do
  let(:signatures) do
    loader = RBS::EnvironmentLoader.new(core_root: nil)
    loader.add(path: Pathname(__dir__).join("../../sig"))
    RBS::Environment.from_loader(loader)
  end

  def instance_signatures(klass)
    entry = signatures.class_decls.fetch(RBS::TypeName.parse("::#{klass.name}"))
    entry.each_decl.flat_map(&:members).grep(RBS::AST::Members::MethodDefinition)
      .select { |member| member.instance? && member.name != :initialize }
  end

  # Positional names are local to Ruby. A block can be consumed via yield.
  def check_parameters(method, type)
    parameters = method.parameters.group_by(&:first)
    expect(parameters.fetch(:req, []).size).to eq(type.required_positionals.size)
    expect(parameters.fetch(:opt, []).size).to eq(type.optional_positionals.size)
    expect(parameters.key?(:rest)).to eq(!type.rest_positionals.nil?)
    expect(parameters.fetch(:keyreq, []).map(&:last)).to match_array(type.required_keywords.keys)
    expect(parameters.fetch(:key, []).map(&:last)).to match_array(type.optional_keywords.keys)
    expect(parameters.key?(:keyrest)).to eq(!type.rest_keywords.nil?)
  end

  {
    Phronomy::Agent::EngineEnvironment => %i[registry existing_registry with_idle_history_owners publish_save],
    Phronomy::WorkflowEngineEnvironment => %i[registry existing_registry],
    Phronomy::MultiAgent::EngineEnvironment => []
  }.each do |implementation, shared|
    context implementation.name do
      let(:contract) { implementation.superclass }

      it "keeps only shared behavior on the base class" do
        expect(contract.public_instance_methods(false)).to match_array(shared)
      end

      it "provides the declared operations and keyword arguments" do
        declarations = instance_signatures(contract) + instance_signatures(implementation)
        operations = implementation.public_instance_methods - Object.public_instance_methods
        expect(operations).to match_array(declarations.map(&:name).uniq)

        declarations.each do |member|
          method = implementation.public_instance_method(member.name)
          aggregate_failures(method.to_s) do
            member.overloads.each { |overload| check_parameters(method, overload.method_type.type) }
          end
        end
      end
    end
  end
end
