# frozen_string_literal: true

require_relative "../execution/execution_context"

module Phronomy
  # Carries per-invocation control, policy, and tracing context through the call stack.
  #
  # +InvocationContext+ is a plain struct-like value carrier that replaces
  # ad-hoc +Thread.current[...]+ propagation.
  # Pass it explicitly wherever context needs to cross a method boundary.
  #
  # Generic conversation/session identity is deliberately not part of this
  # object. Use purpose-specific domain identifiers and application tracing
  # metadata instead.
  #
  # @example Build a context for a new agent invocation
  #   ctx = Phronomy::InvocationContext.new(
  #     task_id: "request-123",
  #     cancellation_token: Phronomy::Concurrency::CancellationToken.timeout_after(30)
  #   )
  #   agent.invoke("Hello", invocation_context: ctx)
  #
  # @api public
  class InvocationContext
    include ExecutionContext

    attr_reader :user_id, :token_budget, :approval_policy, :redaction_policy

    # @api public
    def initialize(
      user_id: nil,
      cancellation_token: nil,
      deadline: nil,
      token_budget: nil,
      approval_policy: nil,
      redaction_policy: nil,
      task_id: nil,
      parent_task_id: nil
    )
      super(
        task_id: task_id, parent_task_id: parent_task_id,
        cancellation_token: cancellation_token, deadline: deadline
      )
      @user_id = user_id
      @token_budget = token_budget
      @approval_policy = approval_policy
      @redaction_policy = redaction_policy
    end

    # Derive a new context without changing the original. A scope can supply
    # its own cancellation token while preserving the caller's identity and
    # policies. Further copies inherit the scope unless explicitly rebound.
    # @api private
    def merge(**overrides)
      copy = InvocationContext.new(
        user_id: overrides.fetch(:user_id, @user_id),
        cancellation_token: overrides.fetch(:cancellation_token, cancellation_token),
        deadline: overrides.fetch(:deadline, deadline),
        token_budget: overrides.fetch(:token_budget, @token_budget),
        approval_policy: overrides.fetch(:approval_policy, @approval_policy),
        redaction_policy: overrides.fetch(:redaction_policy, @redaction_policy),
        task_id: overrides.fetch(:task_id, task_id),
        parent_task_id: overrides.fetch(:parent_task_id, parent_task_id)
      )
      inherit_scope(copy)
    end
  end
end
