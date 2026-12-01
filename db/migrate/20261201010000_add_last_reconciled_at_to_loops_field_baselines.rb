class AddLastReconciledAtToLoopsFieldBaselines < ActiveRecord::Migration[8.1]
  def change
    add_column :loops_field_baselines, :last_reconciled_at, :datetime
  end
end
