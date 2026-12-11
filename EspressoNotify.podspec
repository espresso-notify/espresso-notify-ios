# EspressoNotify CocoaPods podspec, kept for git-sourced installs only.
# The SDK ships through Swift Package Manager; this spec is not published to the CocoaPods trunk.
# Use it from a Podfile with:
#   pod 'EspressoNotify', :git => 'https://github.com/espresso-notify/espresso-notify-ios.git', :tag => '0.1.0'
# Subspecs mirror the two SwiftPM products: Core / ServiceExtension (Firebase lives in the
# separate EspressoNotifyFCM package).

Pod::Spec.new do |s|
  s.name             = 'EspressoNotify'
  s.version          = '0.1.0'
  s.summary          = 'Espresso Notify iOS SDK — push notification delivery and analytics'
  s.description      = <<-DESC
    Native iOS SDK for Espresso Notify: device registration, event tracking,
    TLS certificate pinning, consent-gating (GDPR/LGPD), and opt-out/erasure.
  DESC
  s.homepage         = 'https://github.com/espresso-notify/espresso-notify-ios'
  s.license          = { :type => 'Apache-2.0', :file => 'LICENSE' }
  s.authors          = ['Espresso Notify', 'Andrey Passos']
  s.source           = { :git => 'https://github.com/espresso-notify/espresso-notify-ios.git', :tag => s.version.to_s }
  s.ios.deployment_target = '15.0'
  s.swift_version    = '6.0'
  # The sources use `package` access between the core and the service extension; SwiftPM
  # passes -package-name itself, CocoaPods does not.
  s.pod_target_xcconfig = { 'OTHER_SWIFT_FLAGS' => '-package-name EspressoNotify' }

  s.subspec 'Core' do |core|
    core.source_files = 'Sources/EspressoNotify/**/*.swift'
    core.resource_bundles = { 'EspressoNotify_Privacy' => ['Sources/EspressoNotify/resources/PrivacyInfo.xcprivacy'] }
  end

  s.subspec 'ServiceExtension' do |ext|
    ext.source_files = 'Sources/EspressoNotifyServiceExtension/**/*.swift'
    ext.dependency    'EspressoNotify/Core'
  end

  s.default_subspec = 'Core'
end
