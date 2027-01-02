# frozen_string_literal: true

# Defer selection of the default store until a Team needs one.
Phronomy::MultiAgent::TeamCoordinator.install_persistence_factory(
  -> { Phronomy::PersistenceComposition.in_memory.multi_agent }
)
