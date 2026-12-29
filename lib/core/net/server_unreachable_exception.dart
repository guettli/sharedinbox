import 'dart:io' show SocketException;

/// Connecting to the mail server failed after all connect retries: DNS
/// failure, refused connection, or no answer to the TCP/TLS connect.
///
/// A [SocketException] so existing "transient network error" handling applies
/// unchanged; its own type tells a failed *connect* apart from a socket error
/// in the middle of a request (a reset keep-alive socket, say), after which
/// the next request usually gets through. Only the former means the next
/// connect will most likely fail too.
class ServerUnreachableException extends SocketException {
  const ServerUnreachableException(super.message, {super.osError});
}
