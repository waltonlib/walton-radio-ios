# 版本變更紀錄：
# 20261218_v01 - 重新產出：CocoaPods 引入 MobileVLCKit ~> 3.6.0，所有 Pod 部署目標統一為 iOS 15.0、關閉 Pod 端簽署

platform :ios, '15.0'
project 'WaltonRadio.xcodeproj'
use_frameworks!

target 'WaltonRadio' do
  pod 'MobileVLCKit', '~> 3.6.0'
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
      config.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
    end
  end
end
