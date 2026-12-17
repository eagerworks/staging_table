# frozen_string_literal: true

require "spec_helper"
require "json"
require "securerandom"

class SerializedTestRecord < ActiveRecord::Base
  self.table_name = "serialized_test_records"

  class EnumType < ActiveRecord::Type::Value
    VALUES = {pending: 10, approved: 20}.freeze

    def serialize(value)
      VALUES.fetch(value) unless value.nil?
    end

    def deserialize(value)
      VALUES.key(value.to_i) unless value.nil?
    end
  end

  attribute :status, EnumType.new

  if ActiveRecord.gem_version >= Gem::Version.new("7.1")
    serialize :preferences, coder: JSON
  else
    serialize :preferences, JSON
  end

  if ActiveRecord.gem_version >= Gem::Version.new("7.0")
    # Keep the test key local to this attribute without changing global Rails settings.
    key = ActiveRecord::Encryption::Key.new(SecureRandom.random_bytes(32))
    encrypts :ssn, key_provider: ActiveRecord::Encryption::KeyProvider.new([key])
  end
end

RSpec.describe "StagingTable with serialized attributes" do
  shared_examples "preserves database representations" do
    let(:connection) { SerializedTestRecord.connection }
    let(:session) { StagingTable::Session.new(SerializedTestRecord) }

    before do
      connection.create_table(SerializedTestRecord.table_name, force: true) do |t|
        t.text :ssn
        t.text :preferences
        t.integer :status
      end
      SerializedTestRecord.reset_column_information
      session.create_table
    end

    after do
      session.drop_table
      connection.drop_table(SerializedTestRecord.table_name, if_exists: true)
    end

    def stage_and_transfer(column, value)
      record = SerializedTestRecord.new(:id => 1, column => value)
      session.insert([record])
      staged = connection.select_value("SELECT #{column} FROM #{session.staging_model.quoted_table_name}")

      expect(session.transfer.inserted).to eq(1)
      transferred = connection.select_value("SELECT #{column} FROM #{SerializedTestRecord.quoted_table_name}")
      [staged, transferred]
    end

    if ActiveRecord.gem_version >= Gem::Version.new("7.0")
      it "transfers the staged ciphertext unchanged and decrypts it on read" do
        ssn = "123-45-6789"
        staged, transferred = stage_and_transfer(:ssn, ssn)

        expect(staged).to be_a(String)
        expect(staged).not_to be_empty
        expect(staged).not_to include(ssn)
        expect(transferred).to eq(staged)
        expect(SerializedTestRecord.find(1).ssn).to eq(ssn)
      end
    end

    it "serializes nested preferences as JSON exactly once" do
      preferences = {"alerts" => {"channels" => ["email", "sms"], "enabled" => false}}

      stage_and_transfer(:preferences, preferences).each do |stored|
        expect(JSON.parse(stored)).to eq(preferences)
      end
      expect(SerializedTestRecord.find(1).preferences).to eq(preferences)
    end

    it "stores the custom type's integer and restores the logical status" do
      stage_and_transfer(:status, :approved).each do |stored|
        expect(Integer(stored)).to eq(20)
      end
      expect(SerializedTestRecord.find(1).status).to eq(:approved)
    end
  end

  context "with PostgreSQL", :postgresql do
    include_examples "preserves database representations"
  end

  context "with MySQL", :mysql do
    include_examples "preserves database representations"
  end

  context "with SQLite", :sqlite do
    include_examples "preserves database representations"
  end
end
