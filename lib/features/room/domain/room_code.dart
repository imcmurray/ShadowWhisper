import 'dart:math';

/// Start of every room code.
const String roomCodePrefix = 'shadow-';

/// Characters a generated code is drawn from, after the prefix.
const String roomCodeAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Number of random characters after the prefix in a generated code.
const int roomCodeRandomLength = 12;

/// Shortest full code, prefix included, that the join screen accepts.
const int minJoinableRoomCodeLength = 10;

/// Example shown in the join field: 'shadow-xxxxxxxxxxxx'.
const String roomCodeHint = '${roomCodePrefix}xxxxxxxxxxxx';

/// Returns [roomCodePrefix] followed by [roomCodeRandomLength] characters,
/// each picked independently from [roomCodeAlphabet].
/// [random] defaults to [Random.secure].
String generateRoomCode({Random? random}) {
  final source = random ?? Random.secure();
  final characters = List.generate(
    roomCodeRandomLength,
    (_) => roomCodeAlphabet[source.nextInt(roomCodeAlphabet.length)],
  ).join();
  return '$roomCodePrefix$characters';
}

/// Whether [code], already trimmed and lowercased, has a form that can be joined.
bool isJoinableRoomCode(String code) {
  return code.startsWith(roomCodePrefix) &&
      code.length >= minJoinableRoomCodeLength;
}
