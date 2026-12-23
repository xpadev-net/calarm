import 'dart:async';

class WakePlanMutationCoordinator {
  Future<void> _tail = Future<void>.value();

  /// Called after a wake plan is created, edited or removed, also by halves.
  void Function()? onPlanChanged;

  Future<T> run<T>(Future<T> Function() operation) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await operation());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }
}
