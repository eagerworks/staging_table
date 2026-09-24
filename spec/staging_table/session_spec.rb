# frozen_string_literal: true

require "spec_helper"

RSpec.describe StagingTable::Session do
  describe "#staging_table_name" do
    let(:limit) { 63 }
    let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, max_identifier_length: limit) }
    let(:table_name) { "users" }
    let(:source_model) { double("source model", table_name: table_name, connection: connection) }
    let(:session) { described_class.new(source_model) }
    let(:random) { "0123456789abcdef" }

    before do
      allow(SecureRandom).to receive(:hex).with(8).and_return(random)
    end

    def generated_name
      session.send(:staging_table_name)
    end

    it "preserves the existing format for short names" do
      expect(generated_name).to eq("staging_users_#{random}")
    end

    it "preserves names exactly at the limit" do
      allow(source_model).to receive(:table_name).and_return("a" * 38)
      expect(generated_name).to eq("staging_#{"a" * 38}_#{random}")
      expect(generated_name.bytesize).to eq(limit)
    end

    context "with a long source table name" do
      let(:table_name) { "a" * 50 }

      it "keeps a readable prefix and the complete random suffix within the limit" do
        expect(generated_name.bytesize).to be <= limit
        expect(generated_name).to match(/\Astaging_a+_[0-9a-f]{8}_#{random}\z/)
      end

      it "distinguishes source names with the same truncated prefix" do
        first_name = generated_name
        allow(source_model).to receive(:table_name).and_return("a" * 49 + "b")
        other_name = described_class.new(source_model).send(:staging_table_name)
        expect(other_name).not_to eq(first_name)
      end

      it "retains differences at the end of the random suffix" do
        allow(SecureRandom).to receive(:hex).with(8).and_return("0" * 16, "0" * 15 + "1")
        first_name = generated_name
        other_name = described_class.new(source_model).send(:staging_table_name)
        expect(first_name).to end_with("0" * 16)
        expect(other_name).to end_with("0" * 15 + "1")
        expect(other_name).not_to eq(first_name)
      end

      it "reuses the same name throughout the session" do
        expect(SecureRandom).to receive(:hex).with(8).once.and_return(random)
        expect(generated_name).to eq(generated_name)
      end
    end

    it "shortens a name one byte over the limit" do
      allow(source_model).to receive(:table_name).and_return("a" * 39)
      expect(generated_name.bytesize).to be <= limit
      expect(generated_name).to end_with("_#{random}")
    end

    context "with multibyte characters" do
      # Each Unicode character occupies three bytes in UTF-8.
      let(:multibyte_name) { "\u9867\u5ba2" }
      let(:table_name) { multibyte_name * 8 }

      it "fits the byte limit without splitting a character" do
        expect(generated_name.bytesize).to be <= limit
        expect(generated_name).to start_with("staging_#{multibyte_name}")
        expect(generated_name).to end_with("_#{random}")
        expect(generated_name).to be_valid_encoding
      end
    end

    context "with a different adapter limit" do
      let(:limit) { 64 }
      let(:table_name) { "a" * 40 }

      it "uses the connection's limit" do
        expect(generated_name.bytesize).to eq(limit)
        expect(generated_name).to end_with("_#{random}")
      end
    end

    context "when only the compact fallback fits" do
      let(:limit) { 33 }
      let(:table_name) { "a" * 50 }

      it "omits the readable portion" do
        expect(generated_name).to match(/\Astaging_[0-9a-f]{8}_#{random}\z/)
        expect(generated_name.bytesize).to eq(limit)
      end
    end

    context "when even the compact fallback cannot fit" do
      let(:limit) { 30 }
      let(:table_name) { "a" * 50 }

      it "raises a clear error" do
        expect { generated_name }.to raise_error(StagingTable::TableError, /30/)
      end
    end
  end

  shared_examples "session" do
    let(:session) { described_class.new(TestUser) }

    before do
      TestUser.delete_all
    end

    after do
      session.drop_table if session.instance_variable_get(:@table_created)
      TestUser.delete_all
    end

    describe "#create_table" do
      it "creates a staging table" do
        session.create_table

        expect(session.staging_model).not_to be_nil
        expect(ActiveRecord::Base.connection.table_exists?(session.staging_model.table_name)).to be true
      end

      it "only creates the table once" do
        session.create_table
        first_table_name = session.staging_model.table_name

        session.create_table
        expect(session.staging_model.table_name).to eq(first_table_name)
      end
    end

    describe "#drop_table" do
      it "drops the staging table" do
        session.create_table
        table_name = session.staging_model.table_name

        session.drop_table

        expect(ActiveRecord::Base.connection.table_exists?(table_name)).to be false
      end

      it "does nothing if table was never created" do
        expect { session.drop_table }.not_to raise_error
      end
    end

    describe "#insert" do
      before { session.create_table }

      it "inserts records into the staging table" do
        records = [
          {name: "John", email: "john@example.com"},
          {name: "Jane", email: "jane@example.com"}
        ]

        session.insert(records)

        expect(session.staging_model.count).to eq(2)
      end

      it "accepts an array of ActiveRecord objects" do
        TestUser.create!(name: "John", email: "john@example.com")
        TestUser.create!(name: "Jane", email: "jane@example.com")

        session.insert(TestUser.all.to_a)

        expect(session.staging_model.count).to eq(2)
        expect(session.staging_model.pluck(:name)).to match_array(%w[John Jane])
      end

      it "accepts an ActiveRecord::Relation" do
        TestUser.create!(name: "John", email: "john@example.com")
        TestUser.create!(name: "Jane", email: "jane@example.com")
        TestUser.create!(name: "Bob", email: "bob@example.com")

        session.insert(TestUser.where(name: %w[John Jane]))

        expect(session.staging_model.count).to eq(2)
        expect(session.staging_model.pluck(:name)).to match_array(%w[John Jane])
      end

      it "raises an error if table not created" do
        new_session = described_class.new(TestUser)
        expect { new_session.insert([{name: "Test"}]) }.to raise_error(StagingTable::Error)
      end
    end

    describe "#transfer" do
      before { session.create_table }

      it "transfers data from staging to source table" do
        session.insert([{name: "John", email: "john@example.com"}])

        session.transfer

        expect(TestUser.count).to eq(1)
        expect(TestUser.first.name).to eq("John")
      end

      it "returns a TransferResult with statistics" do
        session.insert([
          {name: "John", email: "john@example.com"},
          {name: "Jane", email: "jane@example.com"}
        ])

        result = session.transfer

        expect(result).to be_a(StagingTable::TransferResult)
        expect(result.inserted).to eq(2)
        expect(result.total).to eq(2)
      end

      it "returns an empty TransferResult when no records staged" do
        result = session.transfer

        expect(result).to be_a(StagingTable::TransferResult)
        expect(result.empty?).to be true
      end
    end

    describe "method delegation to staging_model" do
      before { session.create_table }

      it "delegates ActiveRecord query methods to the staging model" do
        session.insert([
          {name: "John", email: "john@example.com"},
          {name: "Jane", email: "jane@example.com"}
        ])

        expect(session.count).to eq(2)
        expect(session.where(name: "John").count).to eq(1)
        expect(session.pluck(:name)).to match_array(%w[John Jane])
      end
    end

    describe "callbacks" do
      it "calls before_insert callback" do
        callback_called = false
        session_with_callback = described_class.new(TestUser,
          before_insert: ->(s) { callback_called = true })
        session_with_callback.create_table

        session_with_callback.insert([{name: "John", email: "john@example.com"}])

        expect(callback_called).to be true
        session_with_callback.drop_table
      end

      it "calls after_insert callback with session and records" do
        received_args = nil
        session_with_callback = described_class.new(TestUser,
          after_insert: ->(s, records) { received_args = [s, records] })
        session_with_callback.create_table

        session_with_callback.insert([{name: "John", email: "john@example.com"}])

        expect(received_args).not_to be_nil
        expect(received_args[0]).to eq(session_with_callback)
        expect(received_args[1]).to be_an(Array)
        # Records can have string or symbol keys depending on source
        record = received_args[1].first
        expect(record[:name] || record["name"]).to eq("John")
        session_with_callback.drop_table
      end

      it "calls before_transfer callback" do
        callback_called = false
        session_with_callback = described_class.new(TestUser,
          before_transfer: ->(s) { callback_called = true })
        session_with_callback.create_table
        session_with_callback.insert([{name: "John", email: "john@example.com"}])

        session_with_callback.transfer

        expect(callback_called).to be true
        session_with_callback.drop_table
      end

      it "calls after_transfer callback with session and result" do
        received_args = nil
        session_with_callback = described_class.new(TestUser,
          after_transfer: ->(s, result) { received_args = [s, result] })
        session_with_callback.create_table
        session_with_callback.insert([{name: "John", email: "john@example.com"}])

        session_with_callback.transfer

        expect(received_args).not_to be_nil
        expect(received_args[0]).to eq(session_with_callback)
        expect(received_args[1]).to be_a(StagingTable::TransferResult)
        expect(received_args[1].inserted).to eq(1)
        session_with_callback.drop_table
      end

      it "allows modifying staged data in before_transfer callback" do
        session_with_callback = described_class.new(TestUser,
          before_transfer: ->(s) { s.where(name: "Invalid").delete_all })
        session_with_callback.create_table
        session_with_callback.insert([
          {name: "John", email: "john@example.com"},
          {name: "Invalid", email: "invalid@example.com"}
        ])

        result = session_with_callback.transfer

        expect(TestUser.count).to eq(1)
        expect(TestUser.first.name).to eq("John")
        expect(result.inserted).to eq(1)
        session_with_callback.drop_table
      end
    end
  end

  context "with PostgreSQL", :postgresql do
    include_examples "session"

    context "with a 50-character source table name" do
      let(:connection) { ActiveRecord::Base.connection }
      let(:table_name) { "issue18_" + "a" * 42 }
      let(:source_model) { Class.new(ActiveRecord::Base) }
      let(:sessions) { Array.new(2) { described_class.new(source_model) } }

      before do
        connection.create_table(table_name) { |table| table.string :name }
        source_model.table_name = table_name
        stub_const("LongTableNameRecord", source_model)

        # These suffixes would become identical if PostgreSQL truncated the names.
        allow(SecureRandom).to receive(:hex).with(8).and_return("0" * 16, "0" * 15 + "1")
      end

      after do
        sessions.each(&:drop_table)
        connection.drop_table(table_name, if_exists: true)
      end

      it "creates distinct staging tables within the identifier limit" do
        sessions.each(&:create_table)

        names = sessions.map { |session| session.staging_model.table_name }
        expect(names.uniq.size).to eq(2)
        names.each do |name|
          expect(name.bytesize).to be <= connection.max_identifier_length
          expect(connection.table_exists?(name)).to be true
        end
      end
    end

    describe "with options" do
      it "respects excluded_columns option" do
        session = described_class.new(TestUser, excluded_columns: %w[created_at updated_at])
        session.create_table

        expect(session.staging_model.ignored_columns).to include("created_at", "updated_at")

        session.drop_table
      end

      it "respects transfer_strategy option" do
        TestUser.delete_all
        TestUser.create!(name: "Existing", email: "test@example.com")

        session = described_class.new(TestUser,
          excluded_columns: %w[id],
          transfer_strategy: :upsert,
          conflict_target: [:email],
          conflict_action: :update)
        session.create_table
        session.insert([{name: "Updated", email: "test@example.com"}])
        session.transfer

        expect(TestUser.count).to eq(1)
        expect(TestUser.first.name).to eq("Updated")

        session.drop_table
        TestUser.delete_all
      end
    end
  end

  context "with MySQL", :mysql do
    include_examples "session"
  end

  context "with SQLite", :sqlite do
    include_examples "session"

    describe "with options" do
      it "respects excluded_columns option" do
        session = described_class.new(TestUser, excluded_columns: %w[created_at updated_at])
        session.create_table

        expect(session.staging_model.ignored_columns).to include("created_at", "updated_at")

        session.drop_table
      end

      it "respects transfer_strategy option" do
        TestUser.delete_all
        TestUser.create!(name: "Existing", email: "test@example.com")

        session = described_class.new(TestUser,
          excluded_columns: %w[id],
          transfer_strategy: :upsert,
          conflict_target: [:email],
          conflict_action: :update)
        session.create_table
        session.insert([{name: "Updated", email: "test@example.com"}])
        session.transfer

        expect(TestUser.count).to eq(1)
        expect(TestUser.first.name).to eq("Updated")

        session.drop_table
        TestUser.delete_all
      end
    end
  end
end
