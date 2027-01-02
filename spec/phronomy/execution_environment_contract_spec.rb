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

  def check_operations(implementation, inherited)
    declarations = inherited + instance_signatures(implementation)
    operations = implementation.public_instance_methods - Object.public_instance_methods
    expect(operations).to match_array(declarations.map(&:name).uniq)
    declarations.each do |member|
      method = implementation.public_instance_method(member.name)
      aggregate_failures(method.to_s) do
        member.overloads.each { |overload| check_parameters(method, overload.method_type.type) }
      end
    end
  end

  context "Workflow execution environment" do
    let(:implementation) { Phronomy::WorkflowEngineEnvironment }

    it "keeps registration and lookup on the implementation without requiring a base class" do
      expect(implementation.superclass).to eq(Object)
      expect(implementation.public_instance_methods(false)).to include(:registry, :existing_registry)
      expect(Phronomy.const_defined?(:WorkflowExecutionEnvironment, false)).to be(false)
    end

    it "provides all the declared operations and keyword arguments" do
      name = RBS::TypeName.parse("::Phronomy::_WorkflowExecutionEnvironment")
      check_operations(implementation, signatures.interface_decls.fetch(name).decl.members)
    end
  end

  [Phronomy::Agent, Phronomy::MultiAgent].each do |domain|
    context domain.name do
      let(:implementation) { domain::EngineEnvironment }

      it "owns its environment without a provider or an intermediate class" do
        expect(implementation.superclass).to eq(Object)
        expect(domain.const_defined?(:ExecutionEnvironment, false)).to be(false)
        expect(implementation).not_to respond_to(:install_provider)
      end

      it "provides the declared operations and keyword arguments" do
        check_operations(implementation, [])
      end

      it "looks up an absent owner without initializing a Runtime" do
        expect(Phronomy::Runtime).not_to receive(:instance)
        allow(Phronomy::Runtime).to receive(:__default_if_initialized).and_return(nil)
        expect(implementation.existing).to be_nil
      end
    end
  end
end
