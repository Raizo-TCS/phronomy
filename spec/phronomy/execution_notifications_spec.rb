# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::ExecutionNotifications do
  it "reports the original errors from pending and late observers without interrupting delivery" do
    stub_const("Phronomy::ExecutionNotifications", described_class.dup)
    reports = []
    Phronomy::ExecutionNotifications.install_reporter do |kind, error|
      reports << [kind, error]
      raise IOError, "reporter unavailable"
    end

    task = Phronomy::AsyncResult.deferred
    token = Phronomy::Concurrency::CancellationToken.new
    worker = Phronomy::Concurrency::PhysicalCompletionTask.deferred
    observers = {on_complete: task, on_cancel: token, on_physical_complete: worker}
    deliveries = []
    register = lambda do |failure|
      observers.each do |kind, source|
        source.public_send(kind) { raise failure }
        source.public_send(kind) { |*args| deliveries << [kind, args] }
      end
    end

    first = IOError.new("observer failed")
    late = IOError.new("late observer failed")
    register.call(first)
    task.complete(42)
    token.cancel!
    worker.mark_physical_complete!
    register.call(late)

    expect(reports.map(&:first)).to eq(observers.keys * 2)
    expect(reports.first(3).map(&:last)).to all(equal(first))
    expect(reports.last(3).map(&:last)).to all(equal(late))
    expect(deliveries).to eq([[:on_complete, [42, nil]], [:on_cancel, []], [:on_physical_complete, []]] * 2)
    expect(task.wait_result).to eq(42)
    expect(token).to be_cancelled
    expect(worker).to be_physical_complete
  end

  it "does not format a notification error when no logger is configured" do
    Phronomy.with_configuration do |config|
      config.logger = nil
      failure = IOError.new("observer failed")
      expect(failure).not_to receive(:message)
      Phronomy::AsyncResult.completed(42).on_complete { raise failure }
    end
  end

  it "preserves exceptions outside StandardError raised during reporting" do
    reporter = described_class.dup
    reporter.install_reporter { raise Interrupt }
    expect { reporter.report(:on_cancel, IOError.new) }.to raise_error(Interrupt)
  end
end
