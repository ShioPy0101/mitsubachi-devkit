# frozen_string_literal: true

abort "The DevKit system administrator requires Rails development" unless Rails.env.development?

email = "devkit-ai-system-admin@example.test"

User.transaction do
  organization = Organization.find_or_create_by!(name: "DevKit AI / system-admin")
  user = User.find_or_initialize_by(email: email)
  user.password = SecureRandom.hex(24) if user.new_record?
  user.organization ||= organization
  admin_attributes = user.has_attribute?(:system_admin) ? { system_admin: true } : { role: :system_admin }
  user.update!(admin_attributes)

  membership = organization.organization_memberships.find_or_initialize_by(user: user)
  membership.update!(role: :member, status: :active)
end

puts "System administrator  #{email}"
