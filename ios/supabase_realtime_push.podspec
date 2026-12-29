# For apps that still build with CocoaPods; Swift Package Manager reads supabase_realtime_push/Package.swift.
pubspec = File.read(File.join(__dir__, '..', 'pubspec.yaml'))

Pod::Spec.new do |s|
  s.name             = 'supabase_realtime_push'
  s.version          = pubspec[/^version: (\S+)/, 1]
  s.summary          = 'Push notifications for Flutter and Supabase apps, without Firebase.'
  s.homepage         = 'https://github.com/Franklyn-R-Silva/supabase_realtime_push'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = 'Franklyn R. Silva'
  s.source           = { :path => '.' }
  s.source_files     = 'supabase_realtime_push/Sources/supabase_realtime_push/**/*.swift'
  s.resource_bundles = {
    'supabase_realtime_push_privacy' => ['supabase_realtime_push/Sources/supabase_realtime_push/PrivacyInfo.xcprivacy'],
  }
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
