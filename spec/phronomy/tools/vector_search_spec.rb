# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Tools::VectorSearch do
  let(:embeddings) do
    double("Embeddings").tap do |e|
      allow(e).to receive(:embed) { |text| [text.length.to_f] }
    end
  end

  let(:store) { Phronomy::VectorStore::InMemory.new(dimension: 1) }

  let(:tool_class) do
    described_class.from_store(store, embeddings: embeddings, k: 3)
  end

  describe ".from_store / #execute" do
    it "returns a 'no results' message when the store is empty" do
      result = tool_class.new.call({"query" => "anything"})
      expect(result).to eq("No results found.")
    end

    it "returns formatted results when matches exist" do
      store.add(id: "1", embedding: [5.0], metadata: {content: "hello world"})
      result = tool_class.new.call({"query" => "hello"})
      expect(result).to include("hello world")
    end
  end

  describe "cancellation across the two search stages" do
    let(:token) { Phronomy::Concurrency::CancellationToken.new }

    def tool_with(embed:, search:)
      embeddings = Object.new
      embeddings.define_singleton_method(:embed, embed)
      store = Object.new
      store.define_singleton_method(:search, search)
      described_class.from_store(store, embeddings: embeddings, k: 3).new
    end

    it "passes the original token to both operations through the normal offloaded call" do
      seen = []
      vector = [1.0]
      tool = tool_with(
        embed: ->(text, signal = nil) {
          seen << [text, signal]
          vector
        },
        search: ->(query_embedding:, k:, cancellation_token:) {
          seen << [query_embedding, k, cancellation_token]
          [{score: 0.5, metadata: {text: "found"}}]
        }
      )
      result = tool.call_async({query: "q"}, cancellation_token: token).wait_result(timeout: 2)
      expect(result).to eq("[1] (score: 0.5) found")
      expect(seen).to eq([["q", token], [vector, 3, token]])
    end

    it "skips the store when cancellation arrives during embedding" do
      seen = []
      tool = tool_with(
        embed: ->(_text, signal) {
          seen << signal
          signal.cancel!
          [1.0]
        },
        search: ->(**) { raise "unexpected search" }
      )
      expect { tool.call({query: "q"}, cancellation_token: token) }.to raise_error(Phronomy::CancellationError)
      expect(seen).to eq([token])
    end

    it "skips both operations when execute receives a cancelled token" do
      tool = tool_with(
        embed: ->(*) { raise "unexpected embedding" },
        search: ->(**) { raise "unexpected search" }
      )
      token.cancel!
      expect { tool.execute(query: "q", cancellation_token: token) }.to raise_error(Phronomy::CancellationError)
    end

    it "preserves legacy methods with one positional embedding input and only named search inputs" do
      tool = tool_with(
        embed: ->(text, normalize: true) { [normalize ? text.size.to_f : 0.0] },
        search: ->(query_embedding:, k:) { [{score: query_embedding.first, metadata: {text: "limit #{k}"}}] }
      )
      expect(tool.call({query: "q"}, cancellation_token: token)).to eq("[1] (score: 1.0) limit 3")
    end

    it "forwards through rest arguments and omits both token arguments when none was supplied" do
      seen = []
      tool = tool_with(
        embed: ->(text, *args) {
          seen << [text, args]
          [1.0]
        },
        search: ->(query_embedding:, k:, **options) {
          seen << options
          []
        }
      )
      tool.call({query: "q"})
      tool.call({query: "q"}, cancellation_token: token)
      expect(seen).to eq([["q", []], {}, ["q", [token]], {cancellation_token: token}])
    end

    it "does not retry a store that raises ArgumentError inside a supported call" do
      attempts = []
      failure = ArgumentError.new("backend failure")
      tool = tool_with(
        embed: ->(_text, _signal) { [1.0] },
        search: ->(query_embedding:, k:, cancellation_token: nil) {
          attempts << cancellation_token
          raise failure
        }
      )
      expect { tool.call({query: "q"}, cancellation_token: token) }
        .to raise_error(Phronomy::ToolError) { |error| expect(error.cause).to equal(failure) }
      expect(attempts).to eq([token])
    end
  end
end
