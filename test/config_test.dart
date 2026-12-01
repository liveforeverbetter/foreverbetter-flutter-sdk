import 'package:flutter_test/flutter_test.dart';
import 'package:open_wearables_health_sdk/open_wearables_health_sdk.dart';

void main() {
  test('wellnizz default host accepts the mobile SDK sync protocol', () {
    expect(
      OpenWearablesHealthSdkConfig.defaultHost,
      'https://app.wellnizz.com',
    );
  });
}
