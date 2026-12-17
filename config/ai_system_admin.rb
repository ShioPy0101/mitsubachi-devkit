# frozen_string_literal: true

abort "The DevKit system administrator requires Rails development" unless Rails.env.development?

email = "devkit-ai-system-admin@example.test"

User.transaction do
  organization = Organization.find_or_create_by!(name: "DevKit AI / system-admin")
  user = User.find_or_initialize_by(email: email)
  user.password = SecureRandom.hex(24) if user.new_record?
  user.organization ||= organization
  user.update!(role: :system_admin)

  # 管理者も Drive では他の利用者と同じ有効な所属を使う。
  membership = organization.organization_memberships.find_or_initialize_by(user: user)
  membership.update!(role: :member, status: :active)
end

puts "System administrator  #{email}"
