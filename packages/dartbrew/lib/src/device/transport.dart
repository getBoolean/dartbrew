import 'dart:io';

/// Finds devices on the local network and sends apps to them.
///
/// Each target that loads apps over the network implements this with its own
/// ports and messages: CTR uses the Homebrew Launcher netloader, and a later
/// HAC target would use nxlink's different ports and messages.
abstract interface class DeviceTransport {
  /// The addresses of devices that answer within [wait], each emitted once,
  /// in the order they first answer. The stream closes when [wait] expires;
  /// cancel it to stop early.
  Stream<InternetAddress> discover(Duration wait);

  /// Sends [app] to [device], which launches it with [arguments].
  ///
  /// [onProgress], when given, is called with the bytes sent so far and the
  /// total as the transfer advances.
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  });
}

/// A [DeviceTransport] that owns paired discovery messages and verifies that
/// a launched app returned to its loader with the same run ID.
abstract interface class ReturningTransport implements DeviceTransport {
  /// Message written while discovering paired devices within [wait].
  String discoveryPrompt(Duration wait);

  /// Message reported when no paired device answers within [wait].
  String notFoundMessage(Duration wait);

  /// Waits for [device] to report that [runId] returned to the loader.
  Future<void> waitForReturn(InternetAddress device, String runId);
}

/// A [ReturningTransport] that can stage a shared split-JIT runner `.3dsx`
/// and an unlinked `--no-link-platform` `.dill` kernel in one session.
abstract interface class SplitKernelTransport implements ReturningTransport {
  /// Uploads [runner] (`.3dsx`) and [kernel] (`.dill`) to [device] in one
  /// authenticated session, then launches [runner] with [arguments].
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  });
}
