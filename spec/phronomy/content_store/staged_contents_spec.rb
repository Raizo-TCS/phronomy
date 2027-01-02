# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::ContentStore::StagedContents do
  let(:persistence) { Phronomy::PersistenceComposition.in_memory.agent }
  let(:source) { persistence.contents }
  let(:buffer) { described_class.new(source) }

  it "materializes new and historical content together before writing any new bytes" do
    historical = source.put_text("existing")
    expect(source).not_to receive(:put)
    reference = buffer.put_json("message" => "new")
    expect(buffer.fetch_json(reference)).to eq("message" => "new")
    expect(buffer.fetch_text(historical)).to eq("existing")
    expect(buffer.exist?(reference)).to be(true)
    expect(source.exist?(reference)).to be(false)
    expect(buffer.writes.first.bytes).to eq(Phronomy::CanonicalJSON.dump("message" => "new"))
  end

  it "uses the same content identity as the actual store and protects staged bytes from readers" do
    value = "\x00\xFF\x7F".b
    reference = buffer.put(value, canonicalization_version: 1)
    value << "later"
    buffer.fetch(reference) << "reader mutation"
    write = buffer.writes.first
    actual = source.put(write.bytes, canonicalization_version: write.canonicalization_version)
    expect(actual).to eq(reference)
    expect(source.fetch(reference)).to eq("\x00\xFF\x7F".b)
    expect(buffer.fetch(reference)).to eq(source.fetch(reference))
    expect(write.bytes).to be_frozen
  end

  it "keeps the original byte identity and records every write in order across versions" do
    first = buffer.put("abc", canonicalization_version: 1)
    second = buffer.put("abc".b, canonicalization_version: 2)
    expect(first).to eq("sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    expect(second).to eq(first)
    expect(buffer.writes.map(&:canonicalization_version)).to eq([1, 2])
    expect(buffer.writes.map(&:reference)).to eq([first, first])
    expect(buffer.writes.map(&:reference)).to all(be_frozen)
    expect(source.exist?(first)).to be(false)
  end

  it "keeps an issued write list detached from later staging" do
    first = buffer.put_text("first")
    snapshot = buffer.writes
    buffer.put_text("second")
    expect(snapshot.map(&:reference)).to eq([first])
    expect(snapshot).to be_frozen
  end

  it "checks bytes against the captured write and preserves a repository read error" do
    reference = buffer.put_text("saved")
    reader = double("repository")
    verify = -> { Phronomy::ContentStore::Write.verify_all!(buffer.writes, from: reader, mismatch: "different bytes") }
    allow(reader).to receive(:fetch).with(reference).and_return("other")
    expect(&verify).to raise_error(Phronomy::ContentStore::IntegrityError, "different bytes")
    failure = Phronomy::Persistence::NotFoundError.new("missing")
    allow(reader).to receive(:fetch).with(reference).and_raise(failure)
    expect(&verify).to raise_error(failure)
  end
end
