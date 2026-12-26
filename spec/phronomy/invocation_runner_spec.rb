# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::InvocationRunner do
  let(:token) { Phronomy::Concurrency::CancellationToken.new }
  let(:scope) { Phronomy::ExecutionScopeState.new(count: 1) }
  let(:result) { Phronomy::AsyncResult }
  let(:backend) { double("unused backend") }
  let(:unexpected_timer) { ->(*) { raise "unexpected timer" } }

  it "settles initial cancellation before expiry without opening a session" do
    runner = described_class.new(backend: backend, after: unexpected_timer) { raise "unexpected session" }
    token.cancel!
    batch = runner.start(scope: scope, max_concurrency: nil,
      deadline: Phronomy::Concurrency::Deadline.in(0), cancellation_token: token) { raise "unexpected job" }

    expect { batch.wait_result(timeout: 1) }.to raise_error(Phronomy::ExecutionCancellationError) { |error|
      expect(error.outcomes.map(&:status)).to eq([:unfinished])
    }
  end

  it "keeps a completion decision when delivery fails before publication" do
    session = double("session")
    parent = delivery = watch = nil
    runner = described_class.new(backend: backend, after: unexpected_timer) do |context:, entry_actions:, entry_point:, **|
      parent = context
      allow(session).to receive(:register) do |completion:, **|
        delivery = completion
        entry_actions.fetch(entry_point).call(context)
      end
      session
    end
    expect(session).to receive(:post).with(:child_completed, anything) { |_, payload| watch = payload }
    batch = runner.start(scope: scope, max_concurrency: nil, deadline: nil, cancellation_token: token) do
      result.completed(:done)
    end

    expect(scope.__open?).to be(true)
    expect(parent.receive(watch)).to be(true)
    expect(scope.__open?).to be(false)
    expect(batch).not_to be_done
    delivery.fail(IOError.new("lost delivery"))
    expect(batch.wait_result(timeout: 1).map(&:value)).to eq([:done])
  end

  it "reports an uncertain registration and retires an admitted session without retrying" do
    failure = IOError.new("lost registration reply")
    session = double("session", admitted?: true)
    expect(session).to receive(:register).once.and_raise(failure)
    expect(session).to receive(:post).with(:cancel, :incomplete) do
      expect(scope.__open?).to be(false)
    end
    runner = described_class.new(backend: backend, after: unexpected_timer) { session }
    batch = runner.start(scope: scope, max_concurrency: nil, deadline: nil, cancellation_token: token) do
      raise "unexpected job"
    end

    expect { batch.wait_result(timeout: 1) }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.cause).to equal(failure)
      expect(error.outcomes.map(&:status)).to eq([:unfinished])
    }
  end
end
