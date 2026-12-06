# frozen_string_literal: true

abort "The DevKit system administrator requires Rails development" unless Rails.env.development?

email = "devkit-ai-system-admin@example.test"

User.transaction do
  organization = Organization.find_or_create_by!(name: "DevKit AI / system-admin")
  user = User.find_or_initialize_by(email: email)
  user.password = SecureRandom.hex(24) if user.new_record?
  user.organization ||= organization
  user.update!(role: :system_admin)

  membership = organization.organization_memberships.find_or_initialize_by(user: user)
  membership.update!(role: :organization_admin, status: :active)
end

puts "System administrator  #{email}"
