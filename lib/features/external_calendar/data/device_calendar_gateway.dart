import 'package:flutter/services.dart';

import '../../../core/time/time.dart';
import '../domain/external_calendar.dart';

/// Read-only access to the calendars synced to this device.
abstract interface class DeviceCalendarGateway {
  Future<CalendarPermissionStatus> getPermissionStatus();

  Future<CalendarPermissionStatus> requestPermission();

  Future<void> openSettings();

  Future<List<ExternalCalendar>> listCalendars();

  /// Events overlapping [start] to [end]. May also return events just
  /// outside of it.
  Future<List<ExternalCalendarEvent>> fetchEvents({
    required DateTime start,
    required DateTime end,
    required Set<String> calendarIds,
  });
}

class MethodChannelDeviceCalendarGateway implements DeviceCalendarGateway {
  const MethodChannelDeviceCalendarGateway([
    this._channel = const MethodChannel('net.xpadev.calarm/device_calendar'),
  ]);

  final MethodChannel _channel;

  @override
  Future<CalendarPermissionStatus> getPermissionStatus() {
    return _permission('getPermissionStatus');
  }

  @override
  Future<CalendarPermissionStatus> requestPermission() {
    return _permission('requestPermission');
  }

  Future<CalendarPermissionStatus> _permission(String method) async {
    try {
      final status = await _channel.invokeMethod<String>(method);
      return CalendarPermissionStatus.values.asNameMap()[status] ??
          CalendarPermissionStatus.unavailable;
    } on MissingPluginException {
      return CalendarPermissionStatus.unavailable;
    }
  }

  @override
  Future<void> openSettings() => _channel.invokeMethod<void>('openSettings');

  @override
  Future<List<ExternalCalendar>> listCalendars() async {
    final rows = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'listCalendars',
    );
    return [
      for (final row in rows ?? const <Map<Object?, Object?>>[])
        ExternalCalendar(
          id: row['id']! as String,
          name: row['name']! as String,
          accountName: row['accountName']! as String,
          isGoogle: row['isGoogle']! as bool,
          isVisible: row['isVisible']! as bool,
          color: _argb(row['color']),
        ),
    ];
  }

  @override
  Future<List<ExternalCalendarEvent>> fetchEvents({
    required DateTime start,
    required DateTime end,
    required Set<String> calendarIds,
  }) async {
    final rows = await _channel
        .invokeListMethod<Map<Object?, Object?>>('fetchEvents', {
          'startMillis': start.millisecondsSinceEpoch,
          'endMillis': end.millisecondsSinceEpoch,
          'calendarIds': calendarIds.toList(),
        });
    return [
      for (final row in rows ?? const <Map<Object?, Object?>>[]) _event(row),
    ];
  }
}

ExternalCalendarEvent _event(Map<Object?, Object?> row) {
  final id = row['id']! as String;
  final calendarId = row['calendarId']! as String;
  final title = row['title']! as String;
  final color = _argb(row['color']);
  if (row['allDay']! as bool) {
    return AllDayCalendarEvent(
      id: id,
      calendarId: calendarId,
      title: title,
      color: color,
      startDay: _epoch.addDays(row['startDay']! as int),
      endDayExclusive: _epoch.addDays(row['endDayExclusive']! as int),
    );
  }
  return TimedCalendarEvent(
    id: id,
    calendarId: calendarId,
    title: title,
    color: color,
    startAt: DateTime.fromMillisecondsSinceEpoch(row['startMillis']! as int),
    endAt: DateTime.fromMillisecondsSinceEpoch(row['endMillis']! as int),
  );
}

final _epoch = CalendarDay(year: 1970, month: 1, day: 1);

/// Android sends colors as signed 32-bit ints and calendar providers may
/// leave the alpha byte empty, so normalize both to opaque ARGB.
int _argb(Object? value) => ((value! as int) & 0xFFFFFF) | 0xFF000000;
