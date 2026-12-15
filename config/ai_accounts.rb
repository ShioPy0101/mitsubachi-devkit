# frozen_string_literal: true

abort "Listing DevKit accounts requires Rails development" unless Rails.env.development?

accounts = User.where("email LIKE ?", "devkit-ai-%@example.test")
               .includes(:organization, :organization_memberships)
               .order(:email).to_a

if accounts.empty?
  puts "No DevKit accounts found. Use lx ai seed or lx ai system-admin."
else
  puts ["Email", "Role", "Primary organization", "Organization role", "Account status", "Membership status"].join("\t")
  accounts.each do |account|
    membership = account.organization_memberships.find { |entry| entry.organization_id == account.organization_id }
    puts [
      account.email,
      account.system_admin? ? "system_admin" : membership&.role || "member",
      account.organization&.name || "-",
      membership&.role || "-",
      account.suspended? ? "suspended" : "active",
      membership&.status || "-"
    ].join("\t")
  end
end
