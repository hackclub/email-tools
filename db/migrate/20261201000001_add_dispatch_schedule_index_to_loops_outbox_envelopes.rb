class AddDispatchScheduleIndexToLoopsOutboxEnvelopes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :loops_outbox_envelopes,
              [ :status, :next_attempt_at, :created_at ],
              name: "idx_loops_outbox_envelopes_dispatch_schedule",
              algorithm: :concurrently,
              if_not_exists: true
  end

  def down
    remove_index :loops_outbox_envelopes,
                 name: "idx_loops_outbox_envelopes_dispatch_schedule",
                 algorithm: :concurrently,
                 if_exists: true
  end
end
