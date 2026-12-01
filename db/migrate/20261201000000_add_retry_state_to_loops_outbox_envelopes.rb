class AddRetryStateToLoopsOutboxEnvelopes < ActiveRecord::Migration[8.1]
  def change
    add_column :loops_outbox_envelopes, :attempt_count, :integer, default: 0, null: false
    add_column :loops_outbox_envelopes, :next_attempt_at, :datetime

    add_index :loops_outbox_envelopes,
              [ :status, :next_attempt_at, :created_at ],
              name: "idx_loops_outbox_envelopes_dispatch_schedule"
  end
end
