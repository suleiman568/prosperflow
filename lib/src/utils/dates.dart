/// Nigeria is one hour ahead of UTC all year, with no daylight saving.
const _lagosOffset = Duration(hours: 1);

/// [d] as a clock in Lagos shows it, whatever time zone the phone is set to.
///
/// Only for reading the day and time off (`.day`, `.hour`). It is no longer
/// the same moment as [d], so never store, send or compare it with one.
DateTime lagosClock(DateTime d) => d.toUtc().add(_lagosOffset);

/// The moment a clock in Lagos shows this day and time.
DateTime lagosMoment(
  int year, [
  int month = 1,
  int day = 1,
  int hour = 0,
  int minute = 0,
  int second = 0,
]) =>
    DateTime.utc(year, month, day, hour, minute, second).subtract(_lagosOffset);

/// Midnight in Lagos at the start of the day [now] falls on.
DateTime startOfToday(DateTime now) {
  final c = lagosClock(now);
  return lagosMoment(c.year, c.month, c.day);
}

/// Midnight in Lagos at the end of the day [d] falls on.
DateTime startOfNextDay(DateTime d) => _dayFrom(d, 1);

/// Midnight in Lagos at the start of the day before [d]'s.
DateTime startOfPreviousDay(DateTime d) => _dayFrom(d, -1);

DateTime _dayFrom(DateTime d, int days) {
  final c = lagosClock(d);
  return lagosMoment(c.year, c.month, c.day + days);
}

/// [d]'s day in Lagos as a date picker works with it: a plain calendar day,
/// with no time zone.
DateTime calendarDay(DateTime d) {
  final c = lagosClock(d);
  return DateTime(c.year, c.month, c.day);
}

/// [d] as the server must receive it: UTC, and marked as UTC.
///
/// A local time's own `toIso8601String()` carries no time zone, and the server
/// reads such a time as UTC, which saved every Lagos time an hour ahead.
String wireTime(DateTime d) => d.toUtc().toIso8601String();

/// "2026-07-07" — dates in exported reports and their file names.
String formatIsoDate(DateTime d) =>
    lagosClock(d).toIso8601String().substring(0, 10);

/// "09:05" — times in exported reports.
String formatClock24(DateTime d) =>
    lagosClock(d).toIso8601String().substring(11, 16);

const _weekdays = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday',
  'Sunday', //
];
const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August',
  'September', 'October', 'November', 'December', //
];

/// "Tuesday, 7 July 2026" — greeting/date format from the handoff.
String formatFullDate(DateTime d) =>
    '${formatWeekdayDayMonth(d)} ${lagosClock(d).year}';

/// "Today", "Yesterday" or the full date of [d]'s day.
String formatDayLabel(DateTime d, {DateTime? now}) {
  final day = startOfToday(d);
  now ??= DateTime.now();
  if (day == startOfToday(now)) return 'Today';
  if (day == startOfPreviousDay(now)) return 'Yesterday';
  return formatFullDate(d);
}

/// "Friday, 3 July" — expense list date format.
String formatWeekdayDayMonth(DateTime d) {
  final c = lagosClock(d);
  return '${_weekdays[c.weekday - 1]}, ${c.day} ${_months[c.month - 1]}';
}

/// "1 July 2026" — credit "Sold:" date format.
String formatDayMonthYear(DateTime d) {
  final c = lagosClock(d);
  return '${c.day} ${_months[c.month - 1]} ${c.year}';
}

/// "9:05 AM" — sale time in the Reports history detail rows.
String formatTime(DateTime d) {
  final c = lagosClock(d);
  final hour12 = c.hour % 12 == 0 ? 12 : c.hour % 12;
  final minute = c.minute.toString().padLeft(2, '0');
  return '$hour12:$minute ${c.hour < 12 ? 'AM' : 'PM'}';
}

/// "just now" / "5 min ago" / "3 h ago" — sync row timestamp.
String formatAgo(DateTime time, {DateTime? now}) {
  final elapsed = (now ?? DateTime.now()).difference(time);
  if (elapsed.inMinutes < 1) return 'just now';
  if (elapsed.inHours < 1) return '${elapsed.inMinutes} min ago';
  if (elapsed.inDays < 1) return '${elapsed.inHours} h ago';
  return '${elapsed.inDays} d ago';
}

/// Whole calendar days between two moments in Lagos, ignoring the time of day.
/// A sale yesterday afternoon and a check this morning is "1 day", not a
/// fractional 24-hour count.
int _calendarDaysBetween(DateTime from, DateTime to) =>
    startOfToday(to).difference(startOfToday(from)).inDays;

/// "Owed today" / "Owed for 5 days" / "Owed for 2 weeks" / "Owed for 3 months"
/// — how long a credit has gone uncollected, coarsened to the largest natural
/// unit so a market trader sees the age of a debt at a glance.
String owedLabel(DateTime soldAt, {DateTime? now}) {
  final days = _calendarDaysBetween(soldAt, now ?? DateTime.now());
  if (days <= 0) return 'Owed today';
  final String span;
  if (days < 7) {
    span = days == 1 ? '1 day' : '$days days';
  } else if (days < 30) {
    final weeks = days ~/ 7;
    span = weeks == 1 ? '1 week' : '$weeks weeks';
  } else if (days < 365) {
    final months = days ~/ 30;
    span = months == 1 ? '1 month' : '$months months';
  } else {
    final years = days ~/ 365;
    span = years == 1 ? '1 year' : '$years years';
  }
  return 'Owed for $span';
}

/// A credit outstanding long enough to flag as overdue (30+ calendar days).
bool creditIsStale(DateTime soldAt, {DateTime? now}) =>
    _calendarDaysBetween(soldAt, now ?? DateTime.now()) >= 30;
