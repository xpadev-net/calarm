import EventKit
import Flutter
import UIKit

let deviceCalendarChannelName = "net.xpadev.calarm/device_calendar"

/// Read-only access to the device calendars.
/// See docs/platform/device-calendar-channel.md.
final class DeviceCalendarBridge {
  private let channel: FlutterMethodChannel
  private let store = EKEventStore()
  private let queryQueue = DispatchQueue(label: "net.xpadev.calarm.device-calendar")

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: deviceCalendarChannelName,
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getPermissionStatus":
      result(permissionStatus())
    case "requestPermission":
      requestPermission(result: result)
    case "openSettings":
      guard let url = URL(string: UIApplication.openSettingsURLString) else {
        result(nil)
        return
      }
      UIApplication.shared.open(url) { _ in result(nil) }
    case "listCalendars":
      query(result: result) { $0.listCalendars() }
    case "fetchEvents":
      guard
        let arguments = call.arguments as? [String: Any],
        let startMillis = (arguments["startMillis"] as? NSNumber)?.doubleValue,
        let endMillis = (arguments["endMillis"] as? NSNumber)?.doubleValue,
        let calendarIds = arguments["calendarIds"] as? [String]
      else {
        result(
          FlutterError(
            code: "INVALID_REQUEST",
            message: "startMillis, endMillis and calendarIds are required.",
            details: nil
          )
        )
        return
      }
      query(result: result) {
        $0.fetchEvents(
          start: Date(timeIntervalSince1970: startMillis / 1000),
          end: Date(timeIntervalSince1970: endMillis / 1000),
          calendarIds: Set(calendarIds)
        )
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func permissionStatus() -> String {
    let status = EKEventStore.authorizationStatus(for: .event)
    if #available(iOS 17.0, *), status == .fullAccess {
      return "granted"
    }
    switch status {
    case .authorized:
      return "granted"
    case .notDetermined:
      return "notDetermined"
    default:
      // Includes write-only access, which cannot read events.
      return "denied"
    }
  }

  private func requestPermission(result: @escaping FlutterResult) {
    let completion: (Bool, Error?) -> Void = { [weak self] _, error in
      DispatchQueue.main.async {
        if let error {
          result(
            FlutterError(
              code: "UNAVAILABLE", message: error.localizedDescription, details: nil)
          )
          return
        }
        // Drop anything the store cached while it had no access.
        self?.store.reset()
        result(self?.permissionStatus() ?? "denied")
      }
    }
    if #available(iOS 17.0, *) {
      store.requestFullAccessToEvents(completion: completion)
    } else {
      store.requestAccess(to: .event, completion: completion)
    }
  }

  private func query(
    result: @escaping FlutterResult,
    _ block: @escaping (DeviceCalendarBridge) -> [[String: Any]]
  ) {
    guard permissionStatus() == "granted" else {
      result(
        FlutterError(
          code: "PERMISSION_DENIED",
          message: "Calendar permission is not granted.",
          details: nil
        )
      )
      return
    }
    queryQueue.async { [self] in
      let value = block(self)
      DispatchQueue.main.async { result(value) }
    }
  }

  private func listCalendars() -> [[String: Any]] {
    store.calendars(for: .event)
      .sorted { ($0.source?.title ?? "", $0.title) < ($1.source?.title ?? "", $1.title) }
      .map { calendar in
        [
          "id": calendar.calendarIdentifier,
          "name": calendar.title,
          "accountName": calendar.source?.title ?? "",
          "isGoogle": isGoogle(calendar.source),
          "color": argb(calendar.cgColor),
          "isVisible": true,
        ]
      }
  }

  /// EventKit exposes Google accounts only as generic CalDAV sources, so this
  /// goes by the account name. Accounts the user renamed are not recognized,
  /// which is why Settings lets the user pick calendars by hand.
  private func isGoogle(_ source: EKSource?) -> Bool {
    guard let source, source.sourceType == .calDAV else { return false }
    let title = source.title.lowercased()
    return title.contains("gmail") || title.contains("google")
  }

  private func fetchEvents(
    start: Date,
    end: Date,
    calendarIds: Set<String>
  ) -> [[String: Any]] {
    let calendars = store.calendars(for: .event)
      .filter { calendarIds.contains($0.calendarIdentifier) }
    // An empty list must not reach EventKit through a nil `calendars`
    // argument, which would mean "every calendar".
    guard !calendars.isEmpty else { return [] }

    let predicate = store.predicateForEvents(
      withStart: start, end: end, calendars: calendars)
    return store.events(matching: predicate).compactMap(eventPayload)
  }

  private func eventPayload(_ event: EKEvent) -> [String: Any]? {
    let declined =
      event.attendees?.contains {
        $0.isCurrentUser && $0.participantStatus == .declined
      } ?? false
    guard event.status != .canceled, !declined,
      let startDate = event.startDate, let endDate = event.endDate
    else { return nil }

    var payload: [String: Any] = [
      "id": event.eventIdentifier ?? "",
      "calendarId": event.calendar?.calendarIdentifier ?? "",
      "title": event.title ?? "",
      "color": argb(event.calendar?.cgColor),
      "allDay": event.isAllDay,
    ]
    if event.isAllDay {
      // All-day events normally end at 23:59:59 on their last day; stepping
      // back a second also covers an end stored as the following midnight.
      let startDay = epochDay(startDate)
      let lastDay = epochDay(endDate.addingTimeInterval(-1))
      payload["startDay"] = startDay
      payload["endDayExclusive"] = max(startDay, lastDay) + 1
    } else {
      payload["startMillis"] = Int64((startDate.timeIntervalSince1970 * 1000).rounded())
      payload["endMillis"] = Int64((endDate.timeIntervalSince1970 * 1000).rounded())
    }
    return payload
  }

  /// Days since 1970-01-01 of the local calendar date containing `date`.
  private func epochDay(_ date: Date) -> Int {
    let offset = TimeInterval(TimeZone.current.secondsFromGMT(for: date))
    return Int(((date.timeIntervalSince1970 + offset) / 86_400).rounded(.down))
  }

  private func argb(_ color: CGColor?) -> Int64 {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var alpha: CGFloat = 0
    guard let color,
      UIColor(cgColor: color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    else { return 0xFF80_8080 }
    func channel(_ value: CGFloat) -> Int64 {
      Int64((min(max(value, 0), 1) * 255).rounded())
    }
    return 0xFF00_0000 | (channel(red) << 16) | (channel(green) << 8) | channel(blue)
  }
}
