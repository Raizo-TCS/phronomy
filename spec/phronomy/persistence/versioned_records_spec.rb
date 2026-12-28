# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Persistence::VersionedRecords do
  let(:view) { instance_double(Phronomy::Storage::View) }
  let(:table) { instance_double(Phronomy::Storage::Records) }
  let(:collection) { Object.new }
  let(:records) { described_class.new(view, collection) }

  it "rejects storage-specific options before touching the view" do
    expect(view).not_to receive(:atomic)
    expect(view).not_to receive(:records)
    expect { records.owned("one", index: :other) }.to raise_error(ArgumentError, /unknown keyword/)
    expect { records.owned("one", equals: {owner: "two"}) }.to raise_error(ArgumentError, /unknown keyword/)
    expect { records.remove("item", expected_revision: 1) }.to raise_error(ArgumentError, /unknown keyword/)
    expect {
      records.save_snapshot(key: "k", revision: 1, expected: nil, record: "doc", require_active: true)
    }.to raise_error(ArgumentError, /unknown keyword/)
  end

  it "selects the owner index and preserves the requested page" do
    allow(view).to receive(:atomic).and_yield(view)
    allow(view).to receive(:records).with(collection).and_return(table)
    expect(table).to receive(:scan).with(index: :owner, equals: {owner: "one"}, after: "a", limit: 2).and_return([])
    expect(records.owned("one", after: "a", limit: 2)).to eq([])
  end

  it "distinguishes unconditional deletion from a checked initial revision" do
    allow(view).to receive(:records).with(collection).and_return(table)
    expect(table).to receive(:delete).with(key: "first")
    expect(table).to receive(:delete).with(key: "second", expected_revision: 0)
    records.remove("first")
    records.remove("second", expected: 0)
  end
end
