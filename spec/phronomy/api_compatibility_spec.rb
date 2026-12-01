# frozen_string_literal: true

require "spec_helper"
require "json"

# ---------------------------------------------------------------------------
# Public API Compatibility Gate (Issue #210)
#
# Loads the stored API snapshot from spec/fixtures/api_snapshot.json and
# verifies that every method recorded in the snapshot still exists on its
# corresponding class/module.
#
# Purpose:
#   Detect *unintentional* API removals or renames before they land in a
#   release.  Adding new methods is always allowed; removing or renaming a
#   documented public API method will cause this spec to fail.
#
# Updating the snapshot:
#   When an intentional API change is made (e.g. removing a deprecated method
#   or promoting a new one), regenerate the snapshot:
#     bundle exec ruby scripts/api_snapshot.rb --write
#   Commit the updated spec/fixtures/api_snapshot.json together with the
#   code change.
# ---------------------------------------------------------------------------

API_SNAPSHOT_PATH = File.expand_path("../fixtures/api_snapshot.json", __dir__).freeze

RSpec.describe "Public API compatibility gate (Issue #210)" do
  let(:snapshot) { JSON.parse(File.read(API_SNAPSHOT_PATH)) }

  it "snapshot file exists" do
    expect(File).to exist(API_SNAPSHOT_PATH)
  end

  it "snapshot contains at least one entry" do
    expect(snapshot).not_to be_empty
  end

  # For each entry in the snapshot, verify the class/module still exists and
  # every recorded method is still present.
  describe "per-class method presence" do
    # Load the snapshot once at describe-time so we can generate one example
    # per class (helpful for readable failure output).
    snapshot_data = JSON.parse(File.read(API_SNAPSHOT_PATH))

    snapshot_data.each do |entry|
      class_name = entry["name"]
      instance_methods = entry["public_instance_methods"] || []
      class_methods = entry["public_class_methods"] || []

      context class_name do
        let(:klass) do
          # Resolve the constant by name so the spec stays in sync with the
          # codebase without hardcoding the list here.
          Object.const_get(class_name)
        rescue NameError => e
          raise "Snapshot refers to #{class_name} but it no longer exists: #{e.message}"
        end

        it "still exists as a constant" do
          expect(Object.const_defined?(class_name)).to be true
        end

        unless instance_methods.empty?
          it "has all snapshotted public instance methods" do
            current = klass.public_instance_methods
            missing = instance_methods.reject { |m| current.include?(m.to_sym) }
            expect(missing).to be_empty,
              "#{class_name} is missing public instance methods that were in the snapshot:\n" \
              "  #{missing.join(", ")}\n" \
              "If this is intentional, regenerate the snapshot:\n" \
              "  bundle exec ruby scripts/api_snapshot.rb --write"
          end
        end

        unless class_methods.empty?
          it "has all snapshotted public class methods" do
            current = klass.public_methods
            missing = class_methods.reject { |m| current.include?(m.to_sym) }
            expect(missing).to be_empty,
              "#{class_name} is missing public class methods that were in the snapshot:\n" \
              "  #{missing.join(", ")}\n" \
              "If this is intentional, regenerate the snapshot:\n" \
              "  bundle exec ruby scripts/api_snapshot.rb --write"
          end
        end
      end
    end
  end

  describe "management API snapshot scope" do
    def instance_snapshot(name)
      snapshot.find { |entry| entry.fetch("name") == name }.fetch("public_instance_methods")
    end

    it "records public management operations without promoting framework helpers" do
      runtime = instance_snapshot("Phronomy::Runtime")
      expect(runtime).to include("shutdown", "reconcile_shutdown")
      expect(runtime).not_to include("__offload_if_initialized", "__register_shutdown_participant")

      handle = instance_snapshot("Phronomy::Tools::Mcp::CleanupHandle")
      expect(handle).to include("close", "pending", "finish_queued", "offer_failed", "server_origin")
      expect(handle).not_to include("acquire", "attach", "check_admission!", "close_entry")

      change = instance_snapshot("Phronomy::Agent::ExecutionChange")
      expect(change).to include("prepare_in", "prepare_approval_in", "commit_in")
      expect(change).not_to include("perform", "captured_evidence")
      expect(instance_snapshot("Phronomy::MultiAgent::Store")).to include("forget_subagents")
      store_entry = snapshot.find { |entry| entry.fetch("name") == "Phronomy::MultiAgent::Store" }
      expect(store_entry.fetch("public_class_methods")).not_to include("configured", "install_configured_provider")

      transfer = instance_snapshot("Phronomy::Tools::Mcp::CleanupTransfer")
      expect(transfer).to include("accept!")
      expect(transfer).not_to include("receiver?")
    end
  end

  # ToolApprovalRequest and ApprovalEvaluationRequest are @api public,
  # but they intentionally use targeted compatibility checks instead of the
  # reflective API snapshot. The classes also contain framework-facing Ruby-
  # public methods whose YARD contract is private/internal; snapshotting the
  # whole classes would accidentally promote those methods into compatibility
  # promises.
  describe "Phronomy::Agent approval request identity" do
    it "keeps ToolApprovalRequest execution_id as the public logical parent" do
      methods = Phronomy::Agent::ToolApprovalRequest.public_instance_methods

      expect(methods).to include(:execution_id)
      expect(methods).not_to include(:agent_invocation_id)
    end

    it "keeps ApprovalEvaluationRequest value-only at the authorization boundary" do
      methods = Phronomy::Agent::ApprovalEvaluationRequest.public_instance_methods

      expect(methods).to include(
        :agent_id,
        :agent_definition_id,
        :agent_definition_version,
        :execution_id,
        :tool_name,
        :tool_schema
      )
      expect(methods).not_to include(:agent_invocation_id)
      expect(methods).not_to include(:agent)
      expect(methods).not_to include(:tool)
    end
  end
end
