/// Customers, worked out from the credits they took. There is no customer
/// list to keep: a name or number typed on a credit sale is all there is.
library;

import 'models.dart';

/// Everything one customer took on credit.
class CustomerAccount {
  CustomerAccount(this.credits) : assert(credits.isNotEmpty);

  /// Newest sale first, paid ones included.
  final List<Credit> credits;

  /// As typed most recently.
  String get name => credits.first.customerName;

  /// The number typed most recently, or null when there never was one.
  String? get phone => credits
      .map((c) => c.customerPhone)
      .where((p) => normalPhone(p) != null)
      .firstOrNull;

  int get owed => credits.fold(0, (sum, c) => sum + c.balance);

  /// Paid beyond what was owed, on any credit. See [Credit.overpaid].
  int get overpaid => credits.fold(0, (sum, c) => sum + c.overpaid);

  /// What is still owed, oldest debt first: the order payments go in.
  List<Credit> get debts => oldestFirst(credits.where((c) => !c.isPaid));

  /// Every payment with the credit it is for, newest first.
  List<(CreditPayment, Credit)> get payments => [
    for (final credit in credits)
      for (final payment in credit.payments) (payment, credit),
  ]..sort((a, b) => comparePayments(b.$1, a.$1));
}

List<Credit> oldestFirst(Iterable<Credit> credits) =>
    credits.toList()..sort((a, b) {
      final byDate = a.soldAt.compareTo(b.soldAt);
      return byDate != 0 ? byDate : a.saleId.compareTo(b.saleId);
    });

/// Sorts [credits], which are newest first, into customers, the one who bought
/// last first.
///
/// The same phone number is the same customer, however the name is spelled.
/// Without a number the name decides, ignoring capitals and extra spaces; it
/// joins the customer with that name and a number, unless two of them have it.
List<CustomerAccount> groupCustomers(List<Credit> credits) {
  final phonesOf = <String, Set<String>>{};
  for (final credit in credits) {
    final phone = normalPhone(credit.customerPhone);
    if (phone != null) {
      phonesOf.putIfAbsent(nameKey(credit.customerName), () => {}).add(phone);
    }
  }
  final groups = <String, List<Credit>>{};
  for (final credit in credits) {
    final name = nameKey(credit.customerName);
    final phones = phonesOf[name];
    final phone =
        normalPhone(credit.customerPhone) ??
        (phones?.length == 1 ? phones!.single : null);
    groups
        .putIfAbsent(phone == null ? 'name $name' : 'phone $phone', () => [])
        .add(credit);
  }
  return [for (final group in groups.values) CustomerAccount(group)];
}

/// Customers whose name or number matches what is being typed, at most
/// [limit]. None once [name] and [phone] already say exactly who it is.
List<CustomerAccount> suggestCustomers(
  List<CustomerAccount> customers, {
  required String name,
  required String phone,
  int limit = 3,
}) {
  final typedName = nameKey(name);
  final typedDigits = _digits(phone);
  if (typedName.isEmpty && typedDigits.length < 3) return const [];
  bool matches(CustomerAccount customer) {
    final names = customer.credits.map((c) => nameKey(c.customerName));
    return (typedName.isNotEmpty &&
            names.any(
              (n) => n.startsWith(typedName) || n.contains(' $typedName'),
            )) ||
        (typedDigits.length >= 3 && _phoneContains(customer.phone, phone));
  }

  bool chosen(CustomerAccount customer) =>
      customer.name == name.trim() && (customer.phone ?? '') == phone.trim();

  if (customers.any(chosen)) return const [];
  return customers.where(matches).take(limit).toList();
}

/// Customers who owe and could be the one typed: the same number, or the same
/// name where one of the two has no number.
List<CustomerAccount> owingCustomers(
  List<CustomerAccount> customers, {
  required String name,
  required String phone,
}) {
  final typedName = nameKey(name);
  final typedPhone = normalPhone(phone);
  return [
    for (final customer in customers)
      if (customer.owed > 0 &&
          ((typedPhone != null &&
                  customer.credits.any(
                    (c) => normalPhone(c.customerPhone) == typedPhone,
                  )) ||
              (typedName.isNotEmpty &&
                  (typedPhone == null || customer.phone == null) &&
                  customer.credits.any(
                    (c) => nameKey(c.customerName) == typedName,
                  ))))
        customer,
  ];
}

/// Whether [typed], a whole number or part of one, is in [phone], with or
/// without the country code on either.
bool _phoneContains(String? phone, String typed) {
  final saved = normalPhone(phone);
  if (saved == null) return false;
  final digits = _digits(typed);
  final local = digits.replaceFirst(RegExp('^(00)?(234|227)0?'), '');
  return saved.contains(digits) ||
      (local.length >= 3 && saved.contains(local)) ||
      saved == normalPhone(typed);
}

String nameKey(String name) =>
    name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

String _digits(String text) => text.replaceAll(RegExp('[^0-9]'), '');

/// [phone] as bare digits, the same however it was typed: "+234 803 412 7781"
/// and "0803 412 7781" are both 08034127781. Numbers from Niger lose their
/// country code too. Null when it can't be a phone number.
String? normalPhone(String? phone) {
  if (phone == null) return null;
  var digits = _digits(phone);
  if (digits.startsWith('00')) digits = digits.substring(2);
  if (digits.startsWith('234') && digits.length >= 13) {
    digits = digits.substring(3);
  } else if (digits.startsWith('227') && digits.length == 11) {
    digits = digits.substring(3);
  }
  if (digits.length == 10 && RegExp('^[789]').hasMatch(digits)) {
    digits = '0$digits';
  }
  return digits.length < 8 || digits.length > 15 ? null : digits;
}

/// How a payment of [amount] is spread over [debts], which are oldest first:
/// each is paid off before the next gets anything.
List<(Credit, int)> spreadPayment(List<Credit> debts, int amount) {
  final shares = <(Credit, int)>[];
  var left = amount;
  for (final debt in debts) {
    if (left == 0) break;
    final share = left < debt.balance ? left : debt.balance;
    if (share == 0) continue;
    shares.add((debt, share));
    left -= share;
  }
  return shares;
}
