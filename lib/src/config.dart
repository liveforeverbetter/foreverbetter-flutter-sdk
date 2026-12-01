/// Configuration for the OpenWearablesHealthSdk plugin.
class OpenWearablesHealthSdkConfig {
  const OpenWearablesHealthSdkConfig({this.host = defaultHost});

  /// The default host used when none is provided to `configure()`.
  ///
  /// This is the hosted wellnizz health API. Apps built on wellnizz
  /// do not need to pass a host; point elsewhere only for a self-hosted sync
  /// service.
  ///
  /// The wellnizz API accepts the SDK's `/api/v1/...` sync envelope and
  /// writes it directly to the user's account.
  static const String defaultHost = 'https://app.wellnizz.com';

  /// The host URL for the API (e.g. `https://api.example.com`).
  ///
  /// Only the host part — the SDK appends `/api/v1/...` paths automatically.
  final String host;

  @override
  String toString() => 'OpenWearablesHealthSdkConfig(host: $host)';
}
