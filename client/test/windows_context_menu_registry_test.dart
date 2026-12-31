import 'package:flutter_test/flutter_test.dart';

import 'package:anysend_client/services/windows_integration_service.dart';

bool _hasCommand(List<List<String>> commands, List<String> expected) =>
    commands.any(
      (command) =>
          command.length == expected.length &&
          List.generate(
            expected.length,
            (index) => command[index] == expected[index],
          ).every((matches) => matches),
    );

void _expectCommand(
  List<List<String>> commands,
  List<String> expected, {
  bool present = true,
}) {
  expect(
    _hasCommand(commands, expected),
    present ? isTrue : isFalse,
    reason: expected.join(' '),
  );
}

void main() {
  group('Windows context menu registry', () {
    const parent = r'HKCU\Software\Classes\*\shell\Anysend';
    const extended = '$parent\\ExtendedSubCommandsKey';
    const shell = '$extended\\Shell';
    const self = '$shell\\SendSelf';
    const pick = '$shell\\SendPick';

    test('uses ExtendedSubCommandsKey/Shell and removes the old layout first', () {
      const exe =
          r"C:\Users\Ammon's PC\AppData\Local\Programs\Anysend\anysend_client.exe";
      final commands = WindowsIntegrationService.contextMenuRegistryCommands(
        exe,
      );

      expect(commands.take(4).toList(), [
        ['delete', '$parent\\SendSelf', '/f'],
        ['delete', '$parent\\SendPick', '/f'],
        ['delete', '$parent\\command', '/f'],
        ['delete', parent, '/ve', '/f'],
      ]);

      _expectCommand(commands, [
        'add',
        parent,
        '/v',
        'MUIVerb',
        '/t',
        'REG_SZ',
        '/d',
        '发送到 Anysend',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        parent,
        '/v',
        'Icon',
        '/t',
        'REG_SZ',
        '/d',
        '"$exe",0',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        parent,
        '/v',
        'ExtendedSubCommandsKey',
        '/t',
        'REG_SZ',
        '/d',
        r'*\shell\Anysend\ExtendedSubCommandsKey',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        self,
        '/v',
        'MUIVerb',
        '/t',
        'REG_SZ',
        '/d',
        '发送给自己',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        pick,
        '/v',
        'MUIVerb',
        '/t',
        'REG_SZ',
        '/d',
        '发送给…',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        '$self\\command',
        '/ve',
        '/t',
        'REG_SZ',
        '/d',
        '"$exe" --send-self "%1"',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        '$pick\\command',
        '/ve',
        '/t',
        'REG_SZ',
        '/d',
        '"$exe" --send-pick "%1"',
        '/f',
      ]);
      _expectCommand(commands, [
        'add',
        '$parent\\SendSelf\\command',
        '/ve',
      ], present: false);
      _expectCommand(commands, [
        'add',
        '$parent\\SendPick\\command',
        '/ve',
      ], present: false);
    });

    test(
      'registration check requires the new tree and rejects legacy keys',
      () {
        final required =
            WindowsIntegrationService.requiredContextMenuRegistryQueries();
        final obsolete =
            WindowsIntegrationService.obsoleteContextMenuRegistryQueries();

        _expectCommand(required, ['query', parent, '/v', 'MUIVerb']);
        _expectCommand(required, [
          'query',
          parent,
          '/v',
          'ExtendedSubCommandsKey',
        ]);
        _expectCommand(required, ['query', extended]);
        _expectCommand(required, ['query', shell]);
        _expectCommand(required, ['query', '$self\\command', '/ve']);
        _expectCommand(required, ['query', '$pick\\command', '/ve']);
        _expectCommand(obsolete, ['query', parent, '/ve']);
        _expectCommand(obsolete, ['query', '$parent\\SendSelf']);
        _expectCommand(obsolete, ['query', '$parent\\SendPick']);
        _expectCommand(obsolete, ['query', '$parent\\command']);
      },
    );
  });
}
