# frozen_string_literal: true

module StagingTable
  class ModelFactory
    def self.build(source_model, table_name, excluded_columns: [], include_soft_deleted: false)
      soft_delete_col = soft_delete_column(source_model) if include_soft_deleted

      Class.new(source_model) do
        self.table_name = table_name
        self.ignored_columns = excluded_columns

        # Ensure we don't inherit STI behavior unless intended for the temp table
        self.inheritance_column = nil unless source_model.inheritance_column == "type" && source_model.columns_hash["type"]

        if soft_delete_col
          default_scope { unscope(where: soft_delete_col) }
        end

        def self.model_name
          ActiveModel::Name.new(self, nil, superclass.name)
        end

        # Prevent the dynamic class from being added to the global constant namespace
        def self.name
          "#{superclass.name}::Staging_#{table_name}"
        end
      end
    end

    def self.soft_delete_column(source_model)
      if source_model.respond_to?(:paranoia_column) && (!source_model.respond_to?(:paranoid?) || source_model.paranoid?)
        column = source_model.paranoia_column
        return column.to_sym unless column.nil? || column.to_s.empty?
      end

      if source_model.respond_to?(:discard_column)
        column = source_model.discard_column
        return column.to_sym unless column.nil? || column.to_s.empty?
      end

      nil
    end
  end
end
