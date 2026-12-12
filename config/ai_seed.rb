# frozen_string_literal: true

abort "AI development fixtures require Rails development" unless Rails.env.development?
abort "Run lx setup --ai with the audio feature branches first" unless AiAudioJob.table_exists?

profiles = %w[off audio vad browser cloud summary quota full]

Organization.transaction do
  profiles.each do |name|
    organization = Organization.find_or_create_by!(name: "DevKit AI / #{name}")
    email = "devkit-ai-#{name}@example.test"
    user = User.find_or_create_by!(email: email) do |record|
      record.password = SecureRandom.hex(24)
      record.organization = organization
    end
    user.update!(organization: organization) if user.organization_id.nil?
    membership = organization.organization_memberships.find_or_initialize_by(user: user)
    membership.update!(role: :organization_admin, status: :active)
    settings = membership.ai_material_membership_setting || membership.build_ai_material_membership_setting
    settings.update!(enabled: name != "off", can_upload: name != "off", can_split: name != "off", can_analyze: name != "off")
    if name != "off" && AiMaterialTenantSetting.column_names.include?("processing_options")
      # Repeated seeding preserves processing settings saved through the system admin screen.
      profile = AiMaterialTenantSetting.find_or_initialize_by(organization: organization)
      if name == "quota" && profile.has_attribute?(:cloud_audio_daily_ms)
        profile.assign_attributes(cloud_audio_daily_ms: 0, cloud_audio_monthly_ms: 0, summary_daily_requests: 0, summary_monthly_requests: 0)
      end
      if profile.processing_options.empty?
        transcription = case name
        when "browser", "summary", "full" then "browser"
        when "cloud", "quota" then "cloud"
        else "none"
        end
        profile.processing_options = AiMaterials::ProcessingOptions::DEFAULTS.merge(
          "enabled" => true, "detection" => %w[vad full].include?(name) ? "browser_vad" : "silence",
          "transcription" => transcription, "gemini" => %w[summary quota full].include?(name)
        )
      end
      profile.save! if profile.changed?
    end
    puts "#{organization.name}  #{email}"
  end
end
