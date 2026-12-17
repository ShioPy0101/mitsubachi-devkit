# frozen_string_literal: true

abort "AI development fixtures require Rails development" unless Rails.env.development?
abort "Run lx setup --ai with the audio release stack first" unless AiAudioJob.table_exists? && defined?(AiUsagePolicy) && AiUsagePolicy.table_exists?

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
    membership.update!(role: :member, status: :active)
    # 検証組織ごとに専用の AI利用ポリシーを使う。再実行しても管理画面で変えた値は保つ。
    policy = AiUsagePolicy.find_or_create_by!(name: "DevKit AI / #{name}") do |record|
      transcription = case name
      when "browser", "summary", "full" then "browser"
      when "cloud", "quota" then "whisper"
      else "none"
      end
      record.assign_attributes(ai_enabled: name != "off", transcription_method: transcription,
        cloud_correction: %w[summary quota full].include?(name))
      if name == "quota"
        record.assign_attributes(usage_limits_enabled: true, cloud_audio_daily_ms: 0, cloud_audio_monthly_ms: 0,
          summary_daily_requests: 0, summary_monthly_requests: 0)
      end
    end
    organization.update!(ai_usage_policy: policy) unless organization.ai_usage_policy_id == policy.id
    if %w[vad full].include?(name)
      # 区間の検出方式は組織ごとの音声処理の調整値。
      profile = AiMaterialTenantSetting.find_or_initialize_by(organization: organization)
      profile.update!(processing_options: { "detection" => "browser_vad" }) if profile.processing_options.empty?
    end
    puts "#{organization.name}  #{email}"
  end
end
