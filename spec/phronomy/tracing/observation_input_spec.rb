# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Tracing::Observation do
  describe "#trace (S05: trace_pii)" do
    let(:recorded_calls) { [] }
    let(:spy_tracer) do
      calls = recorded_calls
      t = double("tracer")
      allow(t).to receive(:trace) do |name, input:, **meta, &block|
        calls << {name: name, input: input}
        block&.call
      end
      t
    end

    let(:traceable_step) do
      Class.new do
        def invoke(input, config: {})
          Phronomy::Tracing::Observation.trace("step", input: input) { input }
        end
      end.new
    end

    after { Phronomy.reset_configuration! }

    it "passes the real input to the tracer when trace_pii is true" do
      Phronomy.configure { |c|
        c.tracer = spy_tracer
        c.trace_pii = true
      }
      traceable_step.invoke("sensitive data")
      expect(recorded_calls.first[:input]).to eq("sensitive data")
    end

    it "passes [REDACTED] to the tracer when trace_pii is false" do
      Phronomy.configure { |c|
        c.tracer = spy_tracer
        c.trace_pii = false
      }
      traceable_step.invoke("sensitive data")
      expect(recorded_calls.first[:input]).to eq("[REDACTED]")
    end
  end
end
