class AddLastReconciledAtToLoopsFieldBaselines < ActiveRecord::Migration[8.1]
  def change
    add_column :loops_field_baselines, :last_reconciled_at, :datetime
    add_index :loops_field_baselines,
              [ :last_reconciled_at, :email_normalized ],
              name: "idx_loops_field_baselines_reconciliation"
  end
end
