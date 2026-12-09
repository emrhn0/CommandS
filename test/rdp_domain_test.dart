import 'package:commands/services/rdp_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an empty domain signs in to the local account', () {
    expect(rdpDomain(null, 'Administrator'), '.');
    expect(rdpDomain('', 'Administrator'), '.');
    expect(rdpDomain('  ', 'Administrator'), '.');
  });

  test('a domain given is used as it is', () {
    expect(rdpDomain('CORP', 'Administrator'), 'CORP');
    expect(rdpDomain('.', 'Administrator'), '.');
  });

  test('a user that names its own domain gets none added', () {
    expect(rdpDomain('', r'CORP\Administrator'), '');
    expect(rdpDomain(null, 'admin@corp.example'), '');
  });
}
