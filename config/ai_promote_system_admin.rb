# frozen_string_literal: true

abort "Promoting a DevKit account requires Rails development" unless Rails.env.development?

email = ENV.fetch("DEVKIT_SYSTEM_ADMIN_EMAIL")
abort "A valid account email is required" unless email.match?(/\A[^@\s]+@[^@\s]+\z/)

user = User.transaction do
  account = User.lock.find_by!(email: email)
  unless account.system_admin?
    admin_attributes = account.has_attribute?(:system_admin) ? { system_admin: true } : { role: :system_admin }
    account.update!(admin_attributes)
  end
  account
end

puts "System administrator  #{user.email}"
