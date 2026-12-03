Pod::Spec.new do |s|
  s.name           = 'DumoniPip'
  s.version        = '1.0.0'
  s.summary        = 'Dumoni PiP status window and pasteboard bridge'
  s.description    = 'Picture-in-Picture status window (AVSampleBufferDisplayLayer) and UIPasteboard access for the Dumoni iPad app.'
  s.author         = ''
  s.homepage       = 'https://docs.expo.dev/modules/'
  s.platforms      = {
    :ios => '15.5'
  }
  s.source         = { git: '' }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'

  # Swift/Objective-C compatibility
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
  }

  s.source_files = "**/*.{h,m,mm,swift,hpp,cpp}"
end
