# Device calendar channel

`net.xpadev.calarm/device_calendar` は、端末に同期済みのカレンダー（Google、iCloud など）を読み取り専用で Flutter に渡す MethodChannel。Google Calendar API や OAuth は使わず、予定は端末の外に送らない。

- Android: `CalendarContract`（`READ_CALENDAR`）
- iOS: EventKit（iOS 17 以降はフルアクセス。書き込み専用の許可では読めないため `denied` として扱う）

## メソッド

| メソッド | 引数 | 戻り値 |
| --- | --- | --- |
| `getPermissionStatus` | なし | `granted` / `denied` / `notDetermined`（iOS のみ） |
| `requestPermission` | なし | 同上。設定でカレンダー表示を ON にした時だけ呼ぶ |
| `openSettings` | なし | なし。OS のアプリ設定を開く |
| `listCalendars` | なし | `id`, `name`, `accountName`, `isGoogle`, `isVisible`, `color` のリスト |
| `fetchEvents` | `startMillis`, `endMillis`, `calendarIds` | 予定のリスト |

予定は `id`, `calendarId`, `title`, `color`, `allDay` を持つ。時刻付きの予定は `startMillis` / `endMillis`、終日予定は `startDay` / `endDayExclusive`（1970-01-01 からの日数）を持つ。終日予定は日付であって時刻ではないため、タイムゾーンで日がずれないよう分けている。

繰り返し予定は OS 側で展開済み。キャンセルされた予定と、自分が辞退した予定は返さない。範囲のすぐ外の予定が混ざることがある。

エラーコード: `PERMISSION_DENIED`, `INVALID_REQUEST`, `UNAVAILABLE`, `BUSY`（Android のみ）。

## Google カレンダーの判定

Android はアカウント種別 `com.google` で判定する。EventKit は Google アカウントを一般的な CalDAV としてしか公開しないため、iOS はアカウント名に `gmail` / `google` を含むかで判定する。名前を変えたアカウントは判定できないので、設定画面で手動で選ぶ。
