# frozen_string_literal: true

# Select the Agent default at the application composition boundary. Binding
# does not create Persistence, global configuration, or a Runtime.
Phronomy::Agent::Base.context_policy(Phronomy::Context::DefaultPolicy.instance)

Phronomy::Agent::DefaultPersistence.install_factory(
  -> { Phronomy::PersistenceComposition.agent }
)

Phronomy::Agent::ExecutionEnvironment.install_provider(lambda { |create:|
  runtime = create ? Phronomy::Runtime.instance : Phronomy::Runtime.__default_if_initialized
  Phronomy::Agent::EngineEnvironment.new(runtime: runtime) if runtime
})

Phronomy::Agent::OutputContract.install_factory(
  ->(schema) { Phronomy::OutputParser::JsonSchemaParser.new(schema: schema) }
)
