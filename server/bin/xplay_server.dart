import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:xplay_server/src/api.dart';
import 'package:xplay_server/src/store.dart';

/// XPlay sync server.
///
/// Compiles to a single native executable with `dart compile exe`, which is
/// the whole reason the server is written in Dart: it shares the domain model
/// with the app and drops onto a small VPS with no runtime to install.
Future<void> main(List<String> arguments) async {
  final runner = CommandRunner<void>(
    'xplay-server',
    'Self-hosted sync server for XPlay.',
  )
    ..addCommand(_ServeCommand())
    ..addCommand(_AddUserCommand())
    ..addCommand(_PasswordCommand())
    ..addCommand(_QuotaCommand())
    ..addCommand(_ListUsersCommand());

  try {
    await runner.run(arguments);
  } on UsageException catch (error) {
    stderr.writeln(error);
    exitCode = 64;
  }
}

/// Shared `--database` option.
abstract class _StoreCommand extends Command<void> {
  _StoreCommand() {
    argParser.addOption(
      'database',
      abbr: 'd',
      defaultsTo: 'xplay.db',
      help: 'Path to the SQLite database file.',
    );
  }

  Store openStore() => Store.open(argResults!['database'] as String);
}

class _ServeCommand extends _StoreCommand {
  _ServeCommand() {
    argParser
      ..addOption(
        'port',
        abbr: 'p',
        defaultsTo: '8080',
        help: 'Port to listen on.',
      )
      ..addOption(
        'address',
        abbr: 'a',
        defaultsTo: '127.0.0.1',
        help: 'Address to bind. Keep the default and put a TLS reverse proxy '
            'in front; use 0.0.0.0 only if something else terminates TLS.',
      )
      ..addFlag(
        'verbose',
        abbr: 'v',
        help: 'Log every request.',
      );
  }

  @override
  String get name => 'serve';

  @override
  String get description => 'Runs the sync server.';

  @override
  Future<void> run() async {
    final store = openStore();
    final port = int.tryParse(argResults!['port'] as String) ?? 8080;
    final address = argResults!['address'] as String;
    final verbose = argResults!['verbose'] as bool;

    if (store.allUsers().isEmpty) {
      stdout.writeln(
        'No accounts exist yet. Create one with:\n'
        '  xplay-server adduser <username>',
      );
    }

    // Expired sessions are cleared on start and then daily.
    store.purgeExpiredTokens();
    Timer.periodic(const Duration(hours: 24), (_) {
      final removed = store.purgeExpiredTokens();
      if (removed > 0) stdout.writeln('Purged $removed expired session(s).');
    });

    final server = await shelf_io.serve(
      buildApi(store, verbose: verbose),
      address,
      port,
    );
    server.autoCompress = true;

    stdout.writeln('XPlay sync server $serverVersion');
    stdout.writeln('Listening on http://${server.address.host}:${server.port}');
    if (address != '127.0.0.1' && address != 'localhost') {
      stdout.writeln(
        'WARNING: bound to a public address. Put HTTPS in front of this — '
        'passwords and sync tokens must not travel in clear text.',
      );
    }

    // Shut down cleanly so WAL is checkpointed.
    ProcessSignal.sigint.watch().listen((_) async {
      stdout.writeln('\nShutting down.');
      await server.close();
      store.close();
      exit(0);
    });
  }
}

class _AddUserCommand extends _StoreCommand {
  _AddUserCommand() {
    argParser.addOption(
      'quota',
      help: 'Upload quota in megabytes for this user. 0 disables uploads.',
      defaultsTo: '0',
    );
  }

  @override
  String get name => 'adduser';

  @override
  String get description => 'Creates an account.';

  @override
  String get invocation => 'xplay-server adduser <username>';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 1) usageException('Provide exactly one username.');

    final store = openStore();
    final username = rest.single;

    if (store.userByName(username) != null) {
      stderr.writeln('An account named "$username" already exists.');
      exitCode = 1;
      return;
    }

    final password = _promptForNewPassword();
    if (password == null) {
      exitCode = 1;
      return;
    }

    final quotaMb = int.tryParse(argResults!['quota'] as String) ?? 0;

    try {
      store.createUser(
        username,
        password: password,
        quotaBytes: quotaMb * 1024 * 1024,
      );
      stdout.writeln(
        'Created "$username"'
        '${quotaMb > 0 ? ' with a $quotaMb MB upload quota' : ''}.',
      );
    } on ArgumentError catch (error) {
      stderr.writeln(error.message);
      exitCode = 1;
    } finally {
      store.close();
    }
  }
}

class _PasswordCommand extends _StoreCommand {
  @override
  String get name => 'passwd';

  @override
  String get description => 'Changes an account password and signs out every '
      'device.';

  @override
  String get invocation => 'xplay-server passwd <username>';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 1) usageException('Provide exactly one username.');

    final store = openStore();
    if (store.userByName(rest.single) == null) {
      stderr.writeln('No account named "${rest.single}".');
      exitCode = 1;
      store.close();
      return;
    }

    final password = _promptForNewPassword();
    if (password == null) {
      exitCode = 1;
      store.close();
      return;
    }

    store.setPassword(rest.single, password);
    stdout.writeln('Password changed. All devices must sign in again.');
    store.close();
  }
}

class _QuotaCommand extends _StoreCommand {
  @override
  String get name => 'quota';

  @override
  String get description => 'Sets an account upload quota, in megabytes.';

  @override
  String get invocation => 'xplay-server quota <username> <megabytes>';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 2) usageException('Provide a username and a size in MB.');

    final megabytes = int.tryParse(rest[1]);
    if (megabytes == null || megabytes < 0) {
      usageException('The size must be a non-negative whole number.');
    }

    final store = openStore();
    store.setQuota(rest[0], megabytes * 1024 * 1024);
    stdout.writeln('Quota for "${rest[0]}" set to $megabytes MB.');
    store.close();
  }
}

class _ListUsersCommand extends _StoreCommand {
  @override
  String get name => 'users';

  @override
  String get description => 'Lists accounts.';

  @override
  Future<void> run() async {
    final store = openStore();
    final users = store.allUsers();
    if (users.isEmpty) {
      stdout.writeln('No accounts yet.');
    } else {
      for (final user in users) {
        final counts = store.countsFor(user.id);
        final used = store.blobBytesUsed(user.id);
        stdout.writeln(
          '${user.username.padRight(20)} '
          '${counts.tracks} tracks, ${counts.playlists} playlists, '
          'uploads ${_mb(used)}/${_mb(user.quotaBytes)}',
        );
      }
    }
    store.close();
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
}

/// Prompts twice for a password, with echo disabled where the terminal allows.
String? _promptForNewPassword() {
  final canHide = stdin.hasTerminal;

  stdout.write('New password: ');
  if (canHide) stdin.echoMode = false;
  final first = stdin.readLineSync() ?? '';
  if (canHide) {
    stdin.echoMode = true;
    stdout.writeln();
  }

  stdout.write('Repeat password: ');
  if (canHide) stdin.echoMode = false;
  final second = stdin.readLineSync() ?? '';
  if (canHide) {
    stdin.echoMode = true;
    stdout.writeln();
  }

  if (first != second) {
    stderr.writeln('Passwords do not match.');
    return null;
  }
  if (first.length < 8) {
    stderr.writeln('Password must be at least 8 characters.');
    return null;
  }
  return first;
}
