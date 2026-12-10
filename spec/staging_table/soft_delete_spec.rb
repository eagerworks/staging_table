# frozen_string_literal: true

require "spec_helper"
require "paranoia"
require "discard"

class ParanoiaSoftDeleteUser < ActiveRecord::Base
  self.table_name = "paranoia_soft_delete_users"
  acts_as_paranoid
end

class DiscardSoftDeleteUser < ActiveRecord::Base
  self.table_name = "discard_soft_delete_users"
  include Discard::Model

  default_scope -> { kept }
end

class CustomParanoiaSoftDeleteUser < ActiveRecord::Base
  self.table_name = "custom_paranoia_soft_delete_users"
  acts_as_paranoid column: :archived_at
  default_scope { where(tenant_id: 1) }
end

class CustomDiscardSoftDeleteUser < ActiveRecord::Base
  self.table_name = "custom_discard_soft_delete_users"
  include Discard::Model

  self.discard_column = :removed_at
  default_scope -> { kept }
  default_scope { where(tenant_id: 1) }
end

RSpec.describe "Soft-delete support (include_soft_deleted)" do
  describe StagingTable::ModelFactory do
    describe ".soft_delete_column" do
      it "identifies the default paranoia_column" do
        expect(described_class.soft_delete_column(ParanoiaSoftDeleteUser)).to eq(:deleted_at)
      end

      it "identifies a custom paranoia_column" do
        expect(described_class.soft_delete_column(CustomParanoiaSoftDeleteUser)).to eq(:archived_at)
      end

      it "identifies the default discard_column" do
        expect(described_class.soft_delete_column(DiscardSoftDeleteUser)).to eq(:discarded_at)
      end

      it "identifies a custom discard_column" do
        expect(described_class.soft_delete_column(CustomDiscardSoftDeleteUser)).to eq(:removed_at)
      end

      it "returns nil for models without Paranoia or Discard" do
        expect(described_class.soft_delete_column(TestUser)).to be_nil
      end
    end

    describe ".build", :sqlite do
      let(:table_name) { "staging_custom_soft_delete_#{SecureRandom.hex(8)}" }

      before do
        ActiveRecord::Base.connection.create_table(ParanoiaSoftDeleteUser.table_name, force: true) do |t|
          t.integer :tenant_id
          t.datetime :deleted_at
        end
        ActiveRecord::Base.connection.create_table(CustomParanoiaSoftDeleteUser.table_name, force: true) do |t|
          t.integer :tenant_id
          t.datetime :archived_at
        end
        ActiveRecord::Base.connection.create_table(CustomDiscardSoftDeleteUser.table_name, force: true) do |t|
          t.integer :tenant_id
          t.datetime :removed_at
        end
        ActiveRecord::Base.connection.create_table(table_name, force: true) do |t|
          t.integer :tenant_id
          t.datetime :deleted_at
          t.datetime :archived_at
          t.datetime :removed_at
        end
        ParanoiaSoftDeleteUser.reset_column_information
        CustomParanoiaSoftDeleteUser.reset_column_information
        CustomDiscardSoftDeleteUser.reset_column_information
      end

      after do
        ActiveRecord::Base.connection.drop_table(table_name, if_exists: true)
        ActiveRecord::Base.connection.drop_table(ParanoiaSoftDeleteUser.table_name, if_exists: true)
        ActiveRecord::Base.connection.drop_table(CustomParanoiaSoftDeleteUser.table_name, if_exists: true)
        ActiveRecord::Base.connection.drop_table(CustomDiscardSoftDeleteUser.table_name, if_exists: true)
        ParanoiaSoftDeleteUser.reset_column_information
        CustomParanoiaSoftDeleteUser.reset_column_information
        CustomDiscardSoftDeleteUser.reset_column_information
      end

      it "preserves other default scopes while unscoping custom paranoia_column" do
        staging_model = described_class.build(
          CustomParanoiaSoftDeleteUser,
          table_name,
          include_soft_deleted: true
        )

        sql = staging_model.all.to_sql
        expect(sql).to include("tenant_id")
        expect(sql).not_to include("archived_at")
        expect(CustomParanoiaSoftDeleteUser.all.to_sql).to include("archived_at")
      end

      it "preserves other default scopes while unscoping custom discard_column" do
        staging_model = described_class.build(
          CustomDiscardSoftDeleteUser,
          table_name,
          include_soft_deleted: true
        )

        sql = staging_model.all.to_sql
        expect(sql).to include("tenant_id")
        expect(sql).not_to include("removed_at")
        expect(CustomDiscardSoftDeleteUser.all.to_sql).to include("removed_at")
      end

      it "does not alter default scopes when include_soft_deleted is false" do
        staging_model = described_class.build(
          ParanoiaSoftDeleteUser,
          table_name,
          include_soft_deleted: false
        )

        expect(staging_model.all.to_sql).to include("deleted_at")
      end

      it "is a no-op for plain models when include_soft_deleted is true" do
        staging_model = described_class.build(
          TestUser,
          table_name,
          include_soft_deleted: true
        )

        expect(staging_model.default_scopes).to eq(TestUser.default_scopes)
      end
    end
  end

  shared_examples "soft-delete staging workflow" do |model_class, soft_delete_column, soft_delete_method|
    before do
      ActiveRecord::Base.connection.create_table(model_class.table_name, force: true) do |t|
        t.integer :tenant_id
        t.string :name
        t.string :email
        t.datetime soft_delete_column
        t.timestamps null: true
      end
      model_class.reset_column_information
    end

    after do
      staging_tables = ActiveRecord::Base.connection.tables.select { |t| t.start_with?("staging_") }
      staging_tables.each do |table|
        ActiveRecord::Base.connection.execute("DROP TABLE IF EXISTS #{table}")
      end
      ActiveRecord::Base.connection.drop_table(model_class.table_name, if_exists: true)
      model_class.reset_column_information
    end

    let(:t1_deleted_at) { Time.utc(2025, 1, 15, 12, 30, 0) }
    let(:t2_deleted_at) { Time.utc(2025, 1, 10, 8, 45, 0) }

    let!(:live_t1) do
      model_class.create!(tenant_id: 1, name: "Live T1", email: "live-t1@example.com")
    end

    let!(:deleted_t1) do
      record = model_class.create!(tenant_id: 1, name: "Deleted T1", email: "deleted-t1@example.com")
      record.public_send(soft_delete_method)
      model_class.unscoped.where(id: record.id).update_all(soft_delete_column => t1_deleted_at)
      model_class.unscoped.find(record.id)
    end

    let!(:live_t2) do
      model_class.create!(tenant_id: 2, name: "Live T2", email: "live-t2@example.com")
    end

    let!(:deleted_t2) do
      record = model_class.create!(tenant_id: 2, name: "Deleted T2", email: "deleted-t2@example.com")
      record.public_send(soft_delete_method)
      model_class.unscoped.where(id: record.id).update_all(soft_delete_column => t2_deleted_at)
      model_class.unscoped.find(record.id)
    end

    it "hides soft-deleted rows in staging by default (option off)" do
      relation = model_class.where(tenant_id: 1)
      visible_ids = nil

      StagingTable.stage(
        model_class,
        transfer_strategy: :upsert,
        conflict_target: [:id],
        conflict_action: :update
      ) do |staging|
        staging.insert_from_query(relation)
        visible_ids = staging.pluck(:id)
      end

      expect(visible_ids).to contain_exactly(live_t1.id)
    end

    it "includes soft-deleted rows on opt-in, restores staged timestamps on upsert, preserves NULL, excludes other tenants, and supports extra columns" do
      relation = model_class.where(tenant_id: 1)
      visible_ids = nil
      staged_tags = nil

      StagingTable.stage(
        model_class,
        include_soft_deleted: true,
        transfer_strategy: :upsert,
        conflict_target: [:id],
        conflict_action: :update,
        extra_columns: {sync_tag: :string}
      ) do |staging|
        staging.insert_from_query(relation)
        visible_ids = staging.pluck(:id)

        staging.update_all(sync_tag: "replayed")
        staged_tags = staging.order(:id).pluck(:sync_tag)

        # Clear target soft-delete timestamps after staging and before transfer
        model_class.unscoped.where(id: [deleted_t1.id, deleted_t2.id]).update_all(soft_delete_column => nil)
        expect(model_class.unscoped.find(deleted_t1.id).public_send(soft_delete_column)).to be_nil
      end

      expect(visible_ids).to contain_exactly(live_t1.id, deleted_t1.id)
      expect(staged_tags).to eq(["replayed", "replayed"])

      # Upsert restores exact staged timestamp on soft-deleted tenant 1 row
      expect(model_class.unscoped.find(deleted_t1.id).public_send(soft_delete_column)).to eq(t1_deleted_at)
      # Preserves NULL on live tenant 1 row
      expect(model_class.unscoped.find(live_t1.id).public_send(soft_delete_column)).to be_nil
      # Excludes other tenant (deleted_t2 was never staged, so its cleared timestamp stays nil)
      expect(model_class.unscoped.find(deleted_t2.id).public_send(soft_delete_column)).to be_nil
      expect(model_class.unscoped.find(live_t2.id).public_send(soft_delete_column)).to be_nil

      # Staging-only extra column is not added to the target table
      model_class.reset_column_information
      expect(model_class.column_names).not_to include("sync_tag")

      # Caller's relation and source model remain untouched
      expect(relation.pluck(:id)).to contain_exactly(live_t1.id)
      expect(model_class.pluck(:id)).to contain_exactly(live_t1.id, live_t2.id, deleted_t2.id)
    end

    it "removes an explicit predicate on the soft-delete column while preserving caller relation and tenant filter" do
      relation = model_class.where(:tenant_id => 1, soft_delete_column => nil)
      visible_ids = nil

      StagingTable.stage(
        model_class,
        include_soft_deleted: true,
        transfer_strategy: :upsert,
        conflict_target: [:id],
        conflict_action: :update
      ) do |staging|
        staging.insert_from_query(relation)
        visible_ids = staging.pluck(:id)
      end

      expect(visible_ids).to contain_exactly(live_t1.id, deleted_t1.id)
      expect(relation.pluck(:id)).to contain_exactly(live_t1.id)
    end
  end

  shared_examples "soft-delete integration" do
    context "with a Paranoia model" do
      include_examples "soft-delete staging workflow", ParanoiaSoftDeleteUser, :deleted_at, :destroy
    end

    context "with a Discard model having a kept-only default scope" do
      include_examples "soft-delete staging workflow", DiscardSoftDeleteUser, :discarded_at, :discard!
    end

    context "with a non-source-model relation passed to insert_from_query" do
      before do
        ActiveRecord::Base.connection.create_table(ParanoiaSoftDeleteUser.table_name, force: true) do |t|
          t.integer :tenant_id
          t.string :name
          t.string :email
          t.datetime :deleted_at
          t.timestamps null: true
        end
        ActiveRecord::Base.connection.create_table(DiscardSoftDeleteUser.table_name, force: true) do |t|
          t.integer :tenant_id
          t.string :name
          t.string :email
          t.datetime :discarded_at
          t.timestamps null: true
        end
        ParanoiaSoftDeleteUser.reset_column_information
        DiscardSoftDeleteUser.reset_column_information
      end

      after do
        staging_tables = ActiveRecord::Base.connection.tables.select { |t| t.start_with?("staging_") }
        staging_tables.each do |table|
          ActiveRecord::Base.connection.execute("DROP TABLE IF EXISTS #{table}")
        end
        ActiveRecord::Base.connection.drop_table(ParanoiaSoftDeleteUser.table_name, if_exists: true)
        ActiveRecord::Base.connection.drop_table(DiscardSoftDeleteUser.table_name, if_exists: true)
        ParanoiaSoftDeleteUser.reset_column_information
        DiscardSoftDeleteUser.reset_column_information
      end

      it "does not unscope relations belonging to a different model" do
        live_user = DiscardSoftDeleteUser.create!(tenant_id: 1, name: "Live", email: "live@example.com")
        deleted_user = DiscardSoftDeleteUser.create!(tenant_id: 1, name: "Deleted", email: "deleted@example.com")
        deleted_user.discard!

        session = StagingTable::Session.new(ParanoiaSoftDeleteUser, include_soft_deleted: true)
        session.create_table

        other_relation = DiscardSoftDeleteUser.all
        expect(other_relation).not_to receive(:unscope)

        prepared = session.send(:prepare_query_relation, other_relation)
        expect(prepared).to equal(other_relation)
        expect(prepared.pluck(:id)).to contain_exactly(live_user.id)
      ensure
        session&.drop_table
      end
    end
  end

  context "with PostgreSQL", :postgresql do
    include_examples "soft-delete integration"
  end

  context "with MySQL", :mysql do
    include_examples "soft-delete integration"
  end

  context "with SQLite", :sqlite do
    include_examples "soft-delete integration"
  end
end
