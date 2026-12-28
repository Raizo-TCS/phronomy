# frozen_string_literal: true

require "forwardable"

# Limit a real backend to the four operations in _StorageBackend.
class ContractOnlyBackend
  extend Forwardable

  def initialize(resources)
    @delegate = Phronomy::Storage::Backends::InMemory.new(resources: resources)
  end

  def_delegators :@delegate, :capabilities, :view, :transaction_open?, :transaction

  def inspect = "#<ContractOnlyBackend>"
end

# A wrapper can delegate all the original View methods without being a View.
class DelegatingBackend < ContractOnlyBackend
  class Reader
    extend Forwardable

    def initialize(view) = @view = view

    def_delegators :@view, :records, :streams, :blobs, :check!, :atomic
  end

  def_delegator :@delegate, :resources

  def view = Reader.new(@delegate.view)
end
