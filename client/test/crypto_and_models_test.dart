import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:anysend_client/models/app_models.dart';
import 'package:anysend_client/services/crypto_service.dart';

void main() {
  test('E2EE 信封加密往返测试 (X25519 + XChaCha20-Poly1305)', () async {
    final crypto = CryptoService();
    final alice = await crypto.generateIdentity();
    final bob = await crypto.generateIdentity();

    const secret = '你好 Anysend！这是一条端到端加密消息 12345。';
    final env = await crypto.encryptForRecipient(
      plaintext: secret,
      senderPrivateKeySeedBase64: alice.privateKeySeedBase64,
      senderPublicKeyBase64: alice.publicKeyBase64,
      recipientPublicKeyBase64: bob.publicKeyBase64,
    );

    final decrypted = await crypto.decryptFromSender(
      recipientPrivateKeySeedBase64: bob.privateKeySeedBase64,
      senderPublicKeyBase64: env.senderPubkey,
      wrappedKeyBase64: env.wrappedKey,
      nonceBase64: env.nonce,
      ciphertextWithMacBase64: env.ciphertext,
    );

    expect(decrypted, secret);
  });

  test('离线文件加密解密往返测试', () async {
    final crypto = CryptoService();
    final fileKey = crypto.generateFileKeyBase64();
    final raw = Uint8List.fromList(utf8.encode('Anysend binary payload test'));

    final encrypted = await crypto.encryptFileBytes(raw, fileKey);
    expect(encrypted, isNot(equals(raw)));

    final decrypted = await crypto.decryptFileBytes(encrypted, fileKey);
    expect(decrypted, equals(raw));
  });

  test('ChatMessage JSON 序列化往返测试', () {
    const msg = ChatMessage(
      msgId: 'msg-1',
      conversationId: 'user-bob',
      fromUserId: 'user-alice',
      fromDeviceId: 'dev-1',
      fromDisplayName: 'Alice',
      isMine: true,
      msgType: 'text',
      text: 'hello',
      mode: TransportMode.lan,
      status: 'sent',
      createdAt: 1700000000,
    );
    final roundTrip = ChatMessage.fromJson(msg.toJson());
    expect(roundTrip.msgId, 'msg-1');
    expect(roundTrip.mode, TransportMode.lan);
    expect(roundTrip.text, 'hello');
  });
}
