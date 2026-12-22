import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var alarmKitBridge: AlarmKitBridge?
  private var deviceCalendarBridge: DeviceCalendarBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    alarmKitBridge = AlarmKitBridge(
      messenger: engineBridge.applicationRegistrar.messenger()
    )
    deviceCalendarBridge = DeviceCalendarBridge(
      messenger: engineBridge.applicationRegistrar.messenger()
    )
  }
}
