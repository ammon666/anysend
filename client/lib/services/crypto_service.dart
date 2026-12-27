import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

class IdentityKeyBundle {
  final String publicKeyBase64;
  final String privateKeySeedBase64;

  const IdentityKeyBundle({
    required this.publicKeyBase64,
    required this.privateKeySeedBase64,
  });
}

class EncryptedEnvelope {
  final String senderPubkey;
  final String wrappedKey;
  final String nonce;
  final String ciphertext;

  const EncryptedEnvelope({
    required this.senderPubkey,
    required this.wrappedKey,
    required this.nonce,
    required this.ciphertext,
  });
}

/// X25519 + HKDF-SHA256 + XChaCha20-Poly1305 端到端信封加密
class CryptoService {
  final X25519 _x25519 = X25519();
  final Xchacha20 _aead = Xchacha20.poly1305Aead();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Sha256 _sha256 = Sha256();
  final Random _rng = Random.secure();

  Future<IdentityKeyBundle> generateIdentity() async {
    final keyPair = await _x25519.newKeyPair();
    final privateBytes = await keyPair.extractPrivateKeyBytes();
    final publicKey = await keyPair.extractPublicKey();
    return IdentityKeyBundle(
      publicKeyBase64: base64Encode(publicKey.bytes),
      privateKeySeedBase64: base64Encode(privateBytes),
    );
  }

  Future<SimpleKeyPair> keyPairFromSeed(String privateKeySeedBase64) async {
    final seed = base64Decode(privateKeySeedBase64);
    return _x25519.newKeyPairFromSeed(seed);
  }

  Future<EncryptedEnvelope> encryptForRecipient({
    required String plaintext,
    required String senderPrivateKeySeedBase64,
    required String senderPublicKeyBase64,
    required String recipientPublicKeyBase64,
  }) async {
    final senderKp = await keyPairFromSeed(senderPrivateKeySeedBase64);
    final recipientPub = SimplePublicKey(
      base64Decode(recipientPublicKeyBase64),
      type: KeyPairType.x25519,
    );

    // 1. 生成一次性随机对称密钥 msgKey 并加密正文
    final msgKeyBytes = _randomBytes(32);
    final msgKey = SecretKey(msgKeyBytes);
    final contentBox = await _aead.encrypt(
      utf8.encode(plaintext),
      secretKey: msgKey,
    );

    // 2. X25519 + HKDF 派生密钥包裹 msgKey
    final shared = await _x25519.sharedSecretKey(
      keyPair: senderKp,
      remotePublicKey: recipientPub,
    );
    final wrapKey = await _hkdf.deriveKey(
      secretKey: shared,
      info: utf8.encode('anysend-msg-wrap-v1'),
    );
    final wrappedBox = await _aead.encrypt(
      msgKeyBytes,
      secretKey: wrapKey,
    );

    return EncryptedEnvelope(
      senderPubkey: senderPublicKeyBase64,
      wrappedKey: base64Encode(wrappedBox.concatenation()),
      nonce: base64Encode(contentBox.nonce),
      ciphertext: base64Encode(
        Uint8List.fromList([...contentBox.cipherText, ...contentBox.mac.bytes]),
      ),
    );
  }

  Future<String> decryptFromSender({
    required String recipientPrivateKeySeedBase64,
    required String senderPublicKeyBase64,
    required String wrappedKeyBase64,
    required String nonceBase64,
    required String ciphertextWithMacBase64,
  }) async {
    final recipientKp = await keyPairFromSeed(recipientPrivateKeySeedBase64);
    final senderPub = SimplePublicKey(
      base64Decode(senderPublicKeyBase64),
      type: KeyPairType.x25519,
    );

    // 1. 解开 msgKey
    final shared = await _x25519.sharedSecretKey(
      keyPair: recipientKp,
      remotePublicKey: senderPub,
    );
    final wrapKey = await _hkdf.deriveKey(
      secretKey: shared,
      info: utf8.encode('anysend-msg-wrap-v1'),
    );
    final wrappedBox = SecretBox.fromConcatenation(
      base64Decode(wrappedKeyBase64),
      nonceLength: _aead.nonceLength,
      macLength: _aead.macAlgorithm.macLength,
    );
    final msgKeyBytes = await _aead.decrypt(wrappedBox, secretKey: wrapKey);

    // 2. 解密消息正文
    final nonce = base64Decode(nonceBase64);
    final ctAndMac = base64Decode(ciphertextWithMacBase64);
    final macLen = _aead.macAlgorithm.macLength;
    final ct = ctAndMac.sublist(0, ctAndMac.length - macLen);
    final mac = Mac(ctAndMac.sublist(ctAndMac.length - macLen));
    final contentBox = SecretBox(ct, nonce: nonce, mac: mac);
    final plainBytes = await _aead.decrypt(
      contentBox,
      secretKey: SecretKey(msgKeyBytes),
    );
    return utf8.decode(plainBytes);
  }

  /// 生成用于离线文件加密的随机 32 字节密钥
  String generateFileKeyBase64() => base64Encode(_randomBytes(32));

  Future<Uint8List> encryptFileBytes(
    Uint8List plainBytes,
    String fileKeyBase64,
  ) async {
    final key = SecretKey(base64Decode(fileKeyBase64));
    final box = await _aead.encrypt(plainBytes, secretKey: key);
    return Uint8List.fromList(box.concatenation());
  }

  Future<Uint8List> decryptFileBytes(
    Uint8List encryptedConcat,
    String fileKeyBase64,
  ) async {
    final key = SecretKey(base64Decode(fileKeyBase64));
    final box = SecretBox.fromConcatenation(
      encryptedConcat,
      nonceLength: _aead.nonceLength,
      macLength: _aead.macAlgorithm.macLength,
    );
    final plain = await _aead.decrypt(box, secretKey: key);
    return Uint8List.fromList(plain);
  }

  Future<String> sha256Hex(List<int> bytes) async {
    final hash = await _sha256.hash(bytes);
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }
}
