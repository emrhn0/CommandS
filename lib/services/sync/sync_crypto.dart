import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

/// The key that seals synced data end to end. Made on the device that turns
/// end-to-end encryption on, shown to the user, and pasted on their other
/// devices. The server only ever sees what it sealed.
class SyncKey {
  SyncKey._(this.bytes);

  final Uint8List bytes;

  static final _random = Random.secure();

  /// A fresh random key.
  factory SyncKey.generate() => SyncKey._(Uint8List.fromList(List.generate(32, (_) => _random.nextInt(256))));

  factory SyncKey.fromBytes(Uint8List bytes) {
    if (bytes.length != 32) throw const FormatException('A sync key is 32 bytes');
    return SyncKey._(Uint8List.fromList(bytes));
  }

  // Crockford's base32: no I, L, O or U, so a key read off the screen or
  // typed by hand is not mistaken.
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// The key as the user sees it: base32 in groups of four, `XXXX-XXXX-…`.
  String get display {
    final out = StringBuffer();
    var buffer = 0, bits = 0, n = 0;
    void put(int v) {
      if (n > 0 && n % 4 == 0) out.write('-');
      out.write(_alphabet[v]);
      n++;
    }

    for (final b in bytes) {
      buffer = (buffer << 8) | b;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        put((buffer >> bits) & 31);
      }
      buffer &= (1 << bits) - 1;
    }
    if (bits > 0) put((buffer << (5 - bits)) & 31);
    return out.toString();
  }

  /// Reads a key as pasted: case, spaces, dashes and the look-alike letters
  /// (O for 0, I and L for 1) do not matter. Returns null for anything that
  /// is not a whole key.
  static SyncKey? parse(String text) {
    final clean = text
        .toUpperCase()
        .replaceAll(RegExp(r'[\s-]'), '')
        .replaceAll('O', '0')
        .replaceAll(RegExp('[IL]'), '1');
    if (clean.length != 52) return null;
    final out = <int>[];
    var buffer = 0, bits = 0;
    for (final ch in clean.split('')) {
      final v = _alphabet.indexOf(ch);
      if (v < 0) return null;
      buffer = (buffer << 5) | v;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        out.add((buffer >> bits) & 0xFF);
      }
      buffer &= (1 << bits) - 1;
    }
    if (out.length != 32) return null;
    return SyncKey._(Uint8List.fromList(out));
  }

  static const _prefix = 'e1:';
  static const _nonceLength = 12;

  static Uint8List _run(bool encrypt, Uint8List key, Uint8List nonce, String bound, Uint8List input) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, Uint8List.fromList(utf8.encode(bound))));
    return cipher.process(input);
  }

  /// Seals [text]. [bound] (the owner and the item) is bound to it, so a sealed
  /// value cannot be moved onto another item or another account.
  String seal(String text, String bound) {
    final nonce = Uint8List.fromList(List.generate(_nonceLength, (_) => _random.nextInt(256)));
    final sealed = _run(true, bytes, nonce, bound, Uint8List.fromList(utf8.encode(text)));
    return _prefix + base64Encode([...nonce, ...sealed]);
  }

  /// Opens what [seal] made. Throws on a wrong key or a changed value.
  String open(String sealed, String bound) {
    if (!sealed.startsWith(_prefix)) throw const FormatException('Unknown format');
    final raw = base64Decode(sealed.substring(_prefix.length));
    if (raw.length <= _nonceLength) throw const FormatException('Too short');
    final nonce = Uint8List.sublistView(raw, 0, _nonceLength);
    return utf8.decode(_run(false, bytes, nonce, bound, Uint8List.sublistView(raw, _nonceLength)));
  }

  static const _checkText = 'commands-sync-key-check-v1';

  /// Stored on the server, so another device can tell a wrong key before it
  /// tries to open anything.
  String checkFor(String userId) => seal(_checkText, 'check:$userId');

  bool matches(String check, String userId) {
    try {
      return open(check, 'check:$userId') == _checkText;
    } catch (_) {
      return false;
    }
  }

  @override
  bool operator ==(Object other) => other is SyncKey && listEquals(other.bytes, bytes);

  @override
  int get hashCode => Object.hashAll(bytes);
}
