# frozen_string_literal: true

require "securerandom"

module StagingTable
  class Session
    attr_reader :source_model, :staging_model, :options

    # Supported callback options:
    #   - before_insert: ->(session) { ... }
    #   - around_insert: ->(session, &operation) { operation.call }
    #   - after_insert: ->(session, records) { ... }
    #   - before_transfer: ->(session) { ... }
    #   - around_transfer: ->(session, &operation) { operation.call }
    #   - after_transfer: ->(session, result) { ... }
    CALLBACK_OPTIONS = %i[before_insert around_insert after_insert before_transfer around_transfer after_transfer].freeze

    def initialize(source_model, **options)
      @source_model = source_model
      config = StagingTable.configuration
      @callbacks = options.slice(*CALLBACK_OPTIONS)
      @options = {
        batch_size: config.default_batch_size,
        transfer_strategy: config.default_transfer_strategy
      }.merge(options.except(*CALLBACK_OPTIONS))
      @table_created = false
    end

    def create_table
      return if @table_created

      payload = {
        source_model: source_model,
        source_table: source_model.table_name,
        staging_table: staging_table_name
      }

      Instrumentation.instrument(:create_table, payload) do
        adapter.create_table(staging_table_name, source_model.table_name, options)
        @staging_model = ModelFactory.build(source_model, staging_table_name, excluded_columns: options[:excluded_columns] || [])
        @table_created = true
      end
    end

    def drop_table
      return unless @table_created

      payload = {
        source_model: source_model,
        source_table: source_model.table_name,
        staging_table: staging_table_name
      }

      Instrumentation.instrument(:drop_table, payload) do
        adapter.drop_table(staging_table_name)
        @table_created = false
        @staging_model = nil
      end
    end

    def insert(records)
      ensure_table_created!

      run_callback(:before_insert, self)

      normalized_records = normalize_records(records)

      payload = {
        source_model: source_model,
        source_table: source_model.table_name,
        staging_table: staging_table_name,
        record_count: normalized_records.size,
        batch_size: options[:batch_size] || 1000
      }

      run_around_callback(:around_insert) do
        Instrumentation.instrument(:insert, payload.dup) do
          BulkInserter.new(staging_model, batch_size: options[:batch_size] || 1000, insert_on_conflict: options[:insert_on_conflict]).insert(normalized_records)
        end
      end

      run_callback(:after_insert, self, normalized_records)
    end

    def insert_from_query(relation)
      ensure_table_created!

      run_callback(:before_insert, self)

      # TODO: Implement direct INSERT INTO SELECT for query-based insertion
      # For now, we'll iterate, but this should be optimized
      payload = {
        source_model: source_model,
        source_table: source_model.table_name,
        staging_table: staging_table_name,
        batch_size: options[:batch_size] || 1000
      }

      all_records = []
      run_around_callback(:around_insert) do
        Instrumentation.instrument(:insert, payload.dup) do |instrumentation_payload|
          inserted = []
          relation.find_in_batches(batch_size: options[:batch_size] || 1000) do |batch|
            records = batch.map(&:attributes)
            inserted.concat(records)
            BulkInserter.new(staging_model, batch_size: options[:batch_size] || 1000, insert_on_conflict: options[:insert_on_conflict]).insert(records)
          end
          instrumentation_payload[:record_count] = inserted.size
          all_records = inserted
        end
      end

      run_callback(:after_insert, self, all_records)
    end

    def transfer
      ensure_table_created!

      run_callback(:before_transfer, self)

      strategy_name = options[:transfer_strategy].to_s.camelize
      begin
        strategy_class = TransferStrategies.const_get(strategy_name)
      rescue NameError
        raise ConfigurationError, "Invalid transfer strategy: #{options[:transfer_strategy]}. Available strategies: insert, upsert."
      end

      payload = {
        source_model: source_model,
        source_table: source_model.table_name,
        staging_table: staging_table_name,
        strategy: options[:transfer_strategy],
        staged_count: staging_model.count
      }

      result = run_around_callback(:around_transfer) do
        Instrumentation.instrument(:transfer, payload.dup) do |instrumentation_payload|
          transfer_result = strategy_class.new(source_model, staging_model, options).transfer
          instrumentation_payload[:result] = transfer_result
          transfer_result
        end
      end

      run_callback(:after_transfer, self, result)

      result
    end

    # Delegate unknown methods to the staging model (e.g. for querying)
    def method_missing(method, *args, &block)
      if staging_model.respond_to?(method)
        staging_model.send(method, *args, &block)
      else
        super
      end
    end

    def respond_to_missing?(method, include_private = false)
      staging_model.respond_to?(method, include_private) || super
    end

    private

    def run_callback(name, *args)
      callback = @callbacks[name]
      return unless callback

      callback.call(*args)
    end

    def run_around_callback(name, &operation)
      callback = @callbacks[name]
      callback ? callback.call(self, &operation) : operation.call
    end

    def adapter
      @adapter ||= Adapters::Base.for(source_model.connection)
    end

    def staging_table_name
      @staging_table_name ||= "staging_#{source_model.table_name}_#{SecureRandom.hex(8)}"
    end

    def ensure_table_created!
      raise TableError, "Staging table has not been created. You must call #create_table or use StagingTable.stage with a block before inserting or transferring data." unless @table_created
    end

    def normalize_records(records)
      return records unless records.is_a?(ActiveRecord::Relation) || records.is_a?(Array)

      records.map { |record| normalize_record(record) }
    end

    def normalize_record(record)
      return record unless record.is_a?(ActiveRecord::Base)

      record.attributes_for_database
    end
  end
end
