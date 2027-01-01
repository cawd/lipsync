Pod::Spec.new do |s|
  s.name           = 'LipSyncNative'
  s.version        = '1.0.0'
  s.summary        = 'LipSync native core'
  s.description    = 'Capture, pairing and transport for the LipSync iPhone app'
  s.author         = 'LipSyncNative'
  s.homepage       = 'https://cawd.dev/lipsync'
  s.license        = { :type => 'Proprietary' }
  s.platforms      = { :ios => '18.0' }
  s.source         = { git: '' }
  s.static_framework = true
  s.swift_version  = '6.0'

  s.dependency 'ExpoModulesCore'
  s.dependency 'EXUpdates'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_VERSION' => '6.0',
    'SWIFT_COMPILATION_MODE' => 'wholemodule',
  }

  s.source_files = "**/*.{h,m,mm,swift}"
end
