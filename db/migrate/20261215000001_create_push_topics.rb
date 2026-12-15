class CreatePushTopics < ActiveRecord::Migration[8.1]
  def change
    # The ntfy topic each agent's pushes go to, at most one each. Both columns
    # hold Active Record Encryption's ciphertext, hence text. See
    # docs/notifications.md.
    create_table :push_topics do |t|
      t.references :agent, null: false, foreign_key: true, index: {unique: true}
      t.text :url, null: false
      t.text :token
      t.timestamps
    end
  end
end
