import 'package:meta/meta.dart';

import 'failures.dart';

/// A value or an [XPlayFailure], never both.
///
/// Used at every layer boundary that can fail for expected reasons (network,
/// disk, bad input). Programming errors still throw — those are bugs, not
/// results. This keeps error handling visible in the type signature instead of
/// hidden in a `try` somewhere up the stack.
@immutable
sealed class Result<T> {
  const Result();

  const factory Result.ok(T value) = Ok<T>;

  const factory Result.err(XPlayFailure failure) = Err<T>;

  /// Runs [body], converting a thrown [XPlayFailure] into [Err].
  ///
  /// Anything else rethrows: unknown exceptions are bugs and should be loud.
  static Result<T> guard<T>(T Function() body) {
    try {
      return Ok(body());
    } on XPlayFailure catch (failure) {
      return Err(failure);
    }
  }

  /// Async twin of [guard].
  static Future<Result<T>> guardAsync<T>(Future<T> Function() body) async {
    try {
      return Ok(await body());
    } on XPlayFailure catch (failure) {
      return Err(failure);
    }
  }

  bool get isOk => this is Ok<T>;

  bool get isErr => this is Err<T>;

  /// The value, or null when this is an [Err].
  T? get valueOrNull => switch (this) {
        Ok<T>(:final value) => value,
        Err<T>() => null,
      };

  /// The failure, or null when this is an [Ok].
  XPlayFailure? get failureOrNull => switch (this) {
        Ok<T>() => null,
        Err<T>(:final failure) => failure,
      };

  T getOrElse(T Function(XPlayFailure failure) fallback) => switch (this) {
        Ok<T>(:final value) => value,
        Err<T>(:final failure) => fallback(failure),
      };

  Result<R> map<R>(R Function(T value) transform) => switch (this) {
        Ok<T>(:final value) => Ok(transform(value)),
        Err<T>(:final failure) => Err(failure),
      };

  Result<R> flatMap<R>(Result<R> Function(T value) transform) =>
      switch (this) {
        Ok<T>(:final value) => transform(value),
        Err<T>(:final failure) => Err(failure),
      };

  R fold<R>({
    required R Function(T value) onOk,
    required R Function(XPlayFailure failure) onErr,
  }) =>
      switch (this) {
        Ok<T>(:final value) => onOk(value),
        Err<T>(:final failure) => onErr(failure),
      };
}

@immutable
final class Ok<T> extends Result<T> {
  const Ok(this.value);

  final T value;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Ok<T> && other.value == value);

  @override
  int get hashCode => Object.hash(Ok, value);

  @override
  String toString() => 'Ok($value)';
}

@immutable
final class Err<T> extends Result<T> {
  const Err(this.failure);

  final XPlayFailure failure;

  /// Re-types an [Err] so a failure can be forwarded from a `Result<A>` into a
  /// `Result<B>` without unwrapping.
  Err<R> cast<R>() => Err<R>(failure);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Err<T> && other.failure.code == failure.code);

  @override
  int get hashCode => Object.hash(Err, failure.code);

  @override
  String toString() => 'Err(${failure.toLogString()})';
}
