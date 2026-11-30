#
# A plugin of the app's own workspace, taken by `path:`: Swift and Objective-C in one module.
#
Pod::Spec.new do |s|
  s.name             = 'path_greeter'
  s.version          = '0.0.1'
  s.summary          = 'A plugin of the workspace, for the e2e test ios_path_plugin.'
  s.description      = <<-DESC
A plugin of the workspace, for the e2e test ios_path_plugin.
                       DESC
  s.homepage         = 'http://example.com'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'rules_flutter' => 'noreply@example.com' }
  s.source           = { :path => '.' }
  s.source_files = 'path_greeter/Sources/path_greeter/**/*.{h,m,swift}'
  s.public_header_files = 'path_greeter/Sources/path_greeter/include/**/*.h'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'

  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  s.resource_bundles = {'path_greeter_privacy' => ['path_greeter/Sources/path_greeter/PrivacyInfo.xcprivacy']}
end
