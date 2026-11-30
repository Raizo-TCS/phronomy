# frozen_string_literal: true

module Phronomy
  module Tools
    # A Tool::Base subclass that wraps a {Phronomy::VectorStore::Base} and
    # a {Phronomy::Embeddings::Base} adapter so that an agent can
    # perform semantic search as a tool call.
    #
    # Do not instantiate this class directly.  Use the factory method
    # {.from_store} to produce a configured subclass, then pass it to your agent.
    #
    # @example
    #   store = Phronomy::VectorStore::InMemory.new
    #   emb   = Phronomy::Embeddings::RubyLLMEmbeddings.new(model: "...")
    #   tool  = Phronomy::Tools::VectorSearch.from_store(store, embeddings: emb,
    #             k: 3, tool_name: "search_docs",
    #             description: "Search the company knowledge base.")
    #   agent = MyAgent.new
    #   agent.tools tool
    #
    # @api public
    class VectorSearch < Phronomy::Tool::Base
      description "Search for relevant documents using semantic similarity."
      param :query, type: :string, desc: "The natural-language search query"

      class << self
        # Build a VectorSearch tool backed by the given store and embeddings adapter.
        #
        # @param store       [Phronomy::VectorStore::Base]
        # @param embeddings  [Phronomy::Embeddings::Base]
        # @param k           [Integer]       number of results to return (default 5)
        # @param tool_name   [String]        name exposed to the LLM
        # @param description [String, nil]   optional description override
        # @return [Class] anonymous subclass of VectorSearch configured with the given store
        # @api public
        def from_store(store, embeddings:, k: 5, tool_name: "vector_search", description: nil)
          klass = Class.new(self)
          klass.tool_name(tool_name)
          klass.description(description || "Search the vector store for documents similar to the query.")

          klass.define_method(:initialize) do
            @store = store
            @embeddings = embeddings
            @k = k
          end

          klass.define_method(:execute) do |query:, cancellation_token: nil|
            cancellation_token&.raise_if_cancelled!
            embedding = if cancellation_token && embed_accepts_token?
              @embeddings.embed(query, cancellation_token)
            else
              @embeddings.embed(query)
            end

            cancellation_token&.raise_if_cancelled!
            search_args = {query_embedding: embedding, k: @k}
            search_args[:cancellation_token] = cancellation_token if cancellation_token && search_accepts_token?
            results = @store.search(**search_args)
            return "No results found." if results.empty?

            results.map.with_index(1) do |r, i|
              content = r.dig(:metadata, :content) ||
                r.dig(:metadata, :text) ||
                r[:metadata].to_s
              "[#{i}] (score: #{r[:score].round(3)}) #{content}"
            end.join("\n")
          end

          klass
        end
      end

      # @api public
      def execute(query:, cancellation_token: nil)
        raise NotImplementedError, "Use VectorSearch.from_store to create a configured instance"
      end

      private

      def embed_accepts_token?
        parameters = @embeddings.method(:embed).parameters
        parameters.any? { |kind, _| kind == :rest } ||
          parameters.count { |kind, _| %i[req opt].include?(kind) } >= 2
      end

      def search_accepts_token?
        @store.method(:search).parameters.any? do |kind, name|
          kind == :keyrest || (%i[key keyreq].include?(kind) && name == :cancellation_token)
        end
      end
    end
  end
end
