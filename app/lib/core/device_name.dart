import 'dart:io';

/// What the settings hold until a device has a name of its own.
const String defaultDeviceName = 'XPlay';

/// A name the user will recognise this device by: the computer's own name on
/// Windows, the phone's model on Android. Falls back to [defaultDeviceName].
Future<String> detectDeviceName() async {
  try {
    if (Platform.isAndroid) {
      // Android's host name is always "localhost"; the model is a system
      // property any app may read.
      final result = await Process.run('getprop', ['ro.product.model']);
      final model = '${result.stdout}'.trim();
      return model.isEmpty ? 'Android' : model;
    }
    final host = Platform.localHostname.trim();
    return host.isEmpty || host == 'localhost' ? defaultDeviceName : host;
  } on Object {
    return defaultDeviceName;
  }
}
