class AddReconciliationIndexToLoopsFieldBaselines < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :loops_field_baselines,
              [ :last_reconciled_at, :email_normalized ],
              name: "idx_loops_field_baselines_reconciliation",
              algorithm: :concurrently,
              if_not_exists: true
  end

  def down
    remove_index :loops_field_baselines,
                 name: "idx_loops_field_baselines_reconciliation",
                 algorithm: :concurrently,
                 if_exists: true
  end
end
