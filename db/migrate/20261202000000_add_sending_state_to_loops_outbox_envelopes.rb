class AddSendingStateToLoopsOutboxEnvelopes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_enum_value :loops_outbox_envelope_status, "sending", if_not_exists: true
    add_column :loops_outbox_envelopes, :sending_started_at, :datetime, if_not_exists: true
    add_column :loops_outbox_envelopes, :sending_context, :jsonb, if_not_exists: true
  end

  def down
    remove_column :loops_outbox_envelopes, :sending_context, if_exists: true
    remove_column :loops_outbox_envelopes, :sending_started_at, if_exists: true
    # PostgreSQL does not support dropping individual values from an enum type in place.
  end
end
